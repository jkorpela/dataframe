# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : operations.rb
# Date    : 12/16/2026
# Author  : Juha Korpela
#
# SPDX-License-Identifier: MIT
#
###############################################################################
#
# This software is licensed under the MIT License. Permission is granted to
# use, copy, modify, merge, publish, distribute, sublicense, and sell copies
# of this software, subject to the terms and conditions of the MIT License.
# All copies or substantial portions of this software must retain the
# copyright and permission notices. For the full license text, see the
# accompanying LICENSE file or visit https://opensource.org/license/mit.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
# THE SOFTWARE.
#
###############################################################################

require_relative 'expression'

class DataFrame
  # Flat table operations for the expandable DataFrame. They use the leaf
  # records in tree order and return frames with the same backend.
  module TableOperations
    UNSET = Object.new.freeze
    private_constant :UNSET

    module Constructors
      # Build a portable column reference. Use & and | to combine predicates.
      def col(name)
        Expression.new([:column, name.to_s], name: name.to_s)
      end

      # Construct a dataframe from a hash of equally sized columns.
      def from_columns(columns, backend: self.backend)
        names = columns.keys.map(&:to_s)
        vectors = columns.values.map(&:to_a)
        raise ArgumentError, 'columns must have equal lengths' if vectors.map(&:size).uniq.size > 1

        from_table(vectors.transpose, names: names, backend: backend)
      end

      # Construct a dataframe from positional records, named hashes, or a
      # Polars::DataFrame. Supply names: when inferring a positional schema.
      def from_table(data, names: nil, backend: self.backend, schema_options: {})
        native = defined?(Polars::DataFrame) && data.is_a?(Polars::DataFrame)
        unless native
          data = data.to_a
          if names.nil? && data.first.is_a?(Hash)
            names = data.flat_map(&:keys).map(&:to_s).uniq
          end
          names ||= fields
          names = names.map(&:to_s)
          data = data.map do |record|
            next record unless record.is_a?(Hash)

            normalized = record.transform_keys(&:to_s)
            names.map { |name| normalized[name] }
          end
          unless data.all? { |record| record.is_a?(Array) && record.size == names.size }
            raise ArgumentError, 'row width must match the column names'
          end
        end
        names = data.columns if native
        raise ArgumentError, 'column names must be unique' if names.uniq.size != names.size

        if self != DataFrame && fields == names
          data = data.rows if native && backend == :ruby
          return new(constructor_records(data, names), backend: backend)
        end

        inferred_frame(data, names, backend, native, schema_options)
      end

      private

      def inferred_frame(data, names, backend, native, schema_options)
        schema = Class.new(DataFrame)
        columns = native ? data.schema : (data.empty? ? names.map { [] } : data.transpose)
        names.each_with_index do |name, index|
          dtype = columns[name] if native
          type = native ? ruby_type(dtype) : inferred_type(columns[index])
          inherited = schema_options.fetch(name, {})
          inherited = {} if type && inherited[:type] && type != inherited[:type]
          options = inherited.merge(type: type || inherited[:type], dtype: dtype || inherited[:dtype])
          schema.field(name, options)
        end
        data = data.rows if native && backend == :ruby
        schema.new(constructor_records(data, names), backend: backend)
      end

      def constructor_records(data, names)
        return data unless data.is_a?(Array)
        return [] if names.empty?
        return data unless data.any? { |record| record.first.is_a?(Array) || record.first.is_a?(Hash) }

        data.map { |record| names.zip(record).to_h }
      end

      def inferred_type(values)
        types = values.compact.map(&:class).uniq
        return types.first if types.size <= 1
        return Float if types.all? { |type| type == Integer || type == Float }
        return TrueClass if types.all? { |type| type == TrueClass || type == FalseClass }

        nil
      end

      def ruby_type(dtype)
        return Integer if dtype.integer?
        return Float if dtype == Polars::Float32 || dtype == Polars::Float64
        return String if dtype == Polars::String
        return TrueClass if dtype == Polars::Boolean
        return Date if dtype == Polars::Date
        return Time if dtype.is_a?(Polars::Datetime)

        nil
      end
    end

    # Ordered column names.
    def columns
      fields
    end

    # Number of leaf records.
    def height
      count
    end
    alias n_rows height

    # Number of columns.
    def width
      fields.size
    end
    alias n_columns width

    # Pair of leaf row count and column count.
    def shape
      polars_backend? ? polars_table.shape : [height, width]
    end

    # Types in column order. Polars mode reports Polars dtypes.
    def dtypes
      polars_backend? ? polars_table.dtypes : types
    end

    # Ordered mapping of columns to types.
    def schema
      fields.zip(dtypes).to_h
    end
    alias collect_schema schema

    # Iterate over leaf rows as arrays or, with named: true, as hashes.
    def each_row(named: false, &block)
      return enum_for(__method__, named: named) unless block

      if polars_backend?
        polars_table.iter_rows(named: named, &block)
      else
        each_leaf { |leaf| block.call(named ? leaf.to_h : leaf.values) }
      end
      self
    end
    alias iter_rows each_row

    # Retrieve one leaf column as an array, even for a single row.
    def get_column(field)
      name = column_name(field)
      if polars_backend?
        polars_table.get_column(name).to_a
      else
        row? ? [col(name)] : col(name)
      end
    end

    # Test whether the dataframe contains any leaf rows.
    def is_empty
      polars_backend? ? polars_table.is_empty : height.zero?
    end

    # Compare column names and leaf values in order.
    def equals(other, null_equal: true)
      return false unless other.is_a?(DataFrame) && fields == other.fields
      return polars_table.equals(other.to_polars, null_equal: null_equal) if polars_backend?

      left = leaf_rows
      right = other.send(:leaf_rows)
      left.size == right.size && left.zip(right).all? do |a, b|
        a.zip(b).all? do |x, y|
          if x.nil? && y.nil?
            null_equal
          elsif x.is_a?(Float) && y.is_a?(Float) && x.nan? && y.nan?
            true
          else
            x == y
          end
        end
      end
    end

    # Materialize the leaf rows as hashes.
    def to_dicts
      each_row(named: true).to_a
    end

    # Materialize columns as a hash of arrays.
    def to_columns
      if polars_backend?
        polars_table.get_columns.to_h { |series| [series.name, series.to_a] }
      else
        records = leaf_rows
        fields.zip(records.empty? ? fields.map { [] } : records.transpose).to_h
      end
    end

    # Select named columns or expressions. Block-only select still selects
    # immediate children using the expandable dataframe API.
    def select(*selectors, **named, &block)
      return super(&block) if selectors.empty? && named.empty?
      raise ArgumentError, 'pass selectors or a block' if block

      if polars_backend?
        expressions = selectors.flatten.map { |item| projection_expression(item, alias_output: true) }
        output = polars_table.select(*expressions, **native_expressions(named))
        return table_result(output)
      end

      expressions = named_projection(selectors, named)
      output = each_row(named: true).map do |record|
        expressions.values.map { |value| evaluate_cell(value, record) }
      end
      table_result(output, names: expressions.keys)
    end

    # Add or replace columns using expressions, scalars, or arrays. A Ruby
    # callable receives each named row. All expressions see the input columns.
    def with_columns(*expressions, **named)
      if polars_backend?
        inputs = expressions.flatten.map { |value| projection_expression(value, alias_output: true) }
        return table_result(polars_table.with_columns(*inputs, **native_expressions(named)))
      end

      additions = named_projection(expressions, named, keep_names: false)
      additions.each_value do |value|
        next unless value.is_a?(Array)
        raise ArgumentError, 'column length must equal the row count' unless value.size == height
      end
      names = fields | additions.keys
      output = each_row(named: true).each_with_index.map do |record, index|
        added = additions.transform_values do |value|
          value.is_a?(Array) ? value[index] : evaluate_cell(value, record)
        end
        record.merge(added).values_at(*names)
      end
      table_result(output, names: names)
    end

    # With keyword arguments, return a frame with assigned columns. The
    # original assign(array) form still replaces the calling row in place.
    def assign(values = UNSET, **columns)
      return super(values) unless values.equal?(UNSET)

      with_columns(**columns)
    end

    # Keep rows matching expressions, a boolean mask, field constraints,
    # or a block receiving each leaf row object.
    def filter(*predicates, **constraints, &block)
      constraints = constraints.map { |name, value| DataFrame.col(column_name(name)) == value }
      tests = predicates + constraints
      tests << each_leaf.map(&block) if block
      return copy_leaf_table if tests.empty?

      tests.grep(Array).each do |mask|
        unless mask.size == height && mask.all? { |value| value.nil? || value == true || value == false }
          raise ArgumentError, 'a boolean mask must contain one boolean or nil per row'
        end
      end
      if polars_backend?
        native = tests.map do |test|
          test.is_a?(Array) ? Polars::Series.new('', test, dtype: Polars::Boolean) : native_value(test)
        end
        return table_result(polars_table.filter(*native), preserve: true)
      end

      output = each_row(named: true).each_with_index.filter_map do |record, index|
        selected = tests.all? do |test|
          (test.is_a?(Array) ? test[index] : evaluate_cell(test, record)) == true
        end
        record.values if selected
      end
      table_result(output, preserve: true)
    end
    alias where filter

    # Return the first n leaf rows.
    def head(n = 5)
      n = [height + n, 0].max if n.negative?
      table_result(polars_backend? ? polars_table.head(n) : leaf_rows.first(n), preserve: true)
    end

    # Return the last n leaf rows.
    def tail(n = 5)
      n = [height + n, 0].max if n.negative?
      table_result(polars_backend? ? polars_table.tail(n) : leaf_rows.last(n), preserve: true)
    end

    # Return a contiguous range of leaf rows. Negative offsets count back.
    def slice(offset, length = nil)
      if polars_backend?
        return table_result(polars_table.slice(offset, length), preserve: true)
      end

      records = leaf_rows
      offset += records.size if offset.negative?
      if offset.negative?
        length += offset unless length.nil?
        offset = 0
      end
      selected = length.nil? ? records[offset..] : records.slice(offset, [length, 0].max)
      table_result(selected || [], preserve: true)
    end

    # Select rows by integer position, allowing repetition.
    def gather(indices, null_on_oob: false)
      indices = indices.to_a
      if polars_backend?
        return table_result(polars_table.gather(indices, null_on_oob: null_on_oob), preserve: true)
      end

      records = leaf_rows
      selected = indices.map do |index|
        records.fetch(index) do
          raise IndexError, "row index #{index} is outside the dataframe" unless null_on_oob

          Array.new(width)
        end
      end
      table_result(selected, preserve: true)
    end
    alias take gather

    # Select every n-th leaf row.
    def gather_every(n, offset = 0)
      raise ArgumentError, 'n must be positive and offset nonnegative' unless n.positive? && offset >= 0

      if polars_backend?
        table_result(polars_table.gather_every(n, offset), preserve: true)
      else
        table_result(leaf_rows.drop(offset).each_slice(n).map(&:first), preserve: true)
      end
    end

    # Add a sequential row index as the first column.
    def with_row_index(name: 'index', offset: 0)
      name = name.to_s
      raise ArgumentError, 'index column already exists' if fields.include?(name)
      raise ArgumentError, 'offset must be nonnegative' if offset.negative?

      if polars_backend?
        return table_result(polars_table.with_row_index(name: name, offset: offset))
      end

      data = leaf_rows.each_with_index.map { |record, index| [offset + index] + record }
      table_result(data, names: [name] + fields)
    end

    # An empty copy of the table schema, or n rows of nulls.
    def clear(n = 0)
      raise ArgumentError, 'row count must be nonnegative' if n.negative?

      values = polars_backend? ? polars_table.clear(n) : Array.new(n) { Array.new(width) }
      table_result(values, preserve: true)
    end

    # Return the leaf rows in reverse order.
    def reverse
      table_result(polars_backend? ? polars_table.reverse : leaf_rows.reverse, preserve: true)
    end

    # Sort by one or more columns. With only a block, sort immediate children.
    def sort(*keys, descending: false, nulls_last: false, maintain_order: true, &block)
      return super(&block) if keys.empty?
      raise ArgumentError, 'pass columns or a block' if block

      names = keys.flatten.map { |key| column_name(key) }
      if polars_backend?
        return table_result(polars_table.sort(names, descending: descending, nulls_last: nulls_last,
                                              maintain_order: maintain_order), preserve: true)
      end

      positions = names.map { |key| fields.index(key) }
      directions = sort_options(descending, names.size)
      null_positions = sort_options(nulls_last, names.size)
      records = leaf_rows.each_with_index.sort do |(left, i), (right, j)|
        comparison = 0
        positions.each_with_index do |position, index|
          comparison = compare_cells(left[position], right[position], directions[index], null_positions[index])
          break unless comparison.zero?
        end
        comparison.zero? ? i <=> j : comparison
      end
      table_result(records.map(&:first), preserve: true)
    end
    alias sort_values sort

    # Remove columns, raising for unknown names when strict is true.
    def drop(*columns, strict: true)
      remove = columns.flatten.map { |name| strict ? column_name(name) : name.to_s }
      if polars_backend?
        return table_result(polars_table.drop(*remove, strict: strict))
      end

      names = fields - remove
      table_result(project_rows(names), names: names)
    end

    # Rename columns using a hash of old names to new names.
    def rename(mapping = nil, strict: true, **named)
      mapping = (mapping || {}).merge(named)
      mapping = mapping.to_h do |from, to|
        [strict ? column_name(from) : from.to_s, to.to_s]
      end
      names = fields.map { |name| mapping.fetch(name, name) }
      raise ArgumentError, 'column names must be unique' if names.uniq.size != names.size

      data = polars_backend? ? polars_table.rename(mapping, strict: strict) : leaf_rows
      table_result(data, names: names, source_names: names.zip(fields).to_h)
    end

    # Cast named columns to Ruby classes or, in Polars mode, Polars dtypes.
    # Set strict: false to replace a failed conversion with nil.
    def cast(mapping = nil, strict: true, **named)
      targets = (mapping || {}).merge(named).to_h { |field, type| [column_name(field), type] }
      if polars_backend?
        return table_result(polars_table.cast(targets.transform_values { |type| native_dtype(type) }, strict: strict))
      end

      output = leaf_rows.map do |record|
        fields.zip(record).map do |name, value|
          targets.key?(name) ? cast_cell(value, targets[name], strict) : value
        end
      end
      table_result(output)
    end
    alias astype cast

    # A positional count alone samples immediate children. Use n: or
    # fraction: to sample leaf rows. A seed is reproducible within a backend.
    def sample(number = nil, n: nil, fraction: nil, with_replacement: false, shuffle: false, seed: nil)
      if number && [n, fraction, seed].all?(&:nil?) && !with_replacement && !shuffle
        return super(number)
      end
      raise ArgumentError, 'specify one sample size' if [number, n, fraction].compact.size > 1

      n ||= number
      if polars_backend?
        return table_result(polars_table.sample(n: n, fraction: fraction, with_replacement: with_replacement,
                                                shuffle: shuffle, seed: seed), preserve: true)
      end

      records = leaf_rows
      size = fraction ? (records.size * fraction).floor : (n || 1)
      if size.negative? || (size > records.size && (!with_replacement || records.empty?))
        raise ArgumentError, 'invalid sample size'
      end
      random = seed.nil? ? Random : Random.new(seed)
      indices = if with_replacement
                  Array.new(size) { random.rand(records.size) }
                else
                  (0...records.size).to_a.sample(size, random: random)
                end
      indices.sort! unless shuffle
      table_result(indices.map { |index| records[index] }, preserve: true)
    end

    # Keep one row for each distinct key. keep accepts first, last, any, or none.
    def unique(subset: nil, keep: :first, maintain_order: true)
      keys = column_names(subset)
      keep = keep.to_sym
      raise ArgumentError, 'unknown duplicate policy' unless %i[first last any none].include?(keep)

      if polars_backend?
        return table_result(polars_table.unique(subset: keys, keep: keep.to_s, maintain_order: maintain_order), preserve: true)
      end

      records = leaf_rows
      positions = keys.map { |key| fields.index(key) }
      occurrences = records.each_index.group_by { |index| records[index].values_at(*positions) }
      selected = occurrences.values.filter_map do |indices|
        keep == :last ? indices.last : indices.first unless keep == :none && indices.size > 1
      end
      table_result(selected.sort.map { |index| records[index] }, preserve: true)
    end
    alias drop_duplicates unique

    # Return true for every row that occurs more than once.
    def is_duplicated
      return polars_table.is_duplicated.to_a if polars_backend?

      records = leaf_rows
      counts = records.tally
      records.map { |record| counts.fetch(record) > 1 }
    end

    # Return true for every row that occurs once.
    def is_unique
      polars_backend? ? polars_table.is_unique.to_a : is_duplicated.map { |value| !value }
    end

    # Return true at repeated keys, preserving the first or last occurrence.
    def duplicated(subset: nil, keep: :first)
      keep = keep.to_sym
      raise ArgumentError, 'keep must be first, last, or none' unless %i[first last none].include?(keep)

      keys = column_names(subset)
      if polars_backend?
        table = polars_table.select(keys)
        return table.is_duplicated.to_a if keep == :none

        key = Polars.struct(keys)
        expression = keep == :first ? key.is_first_distinct : key.is_last_distinct
        return table.select(expression.not_).to_series.to_a
      end

      records = project_rows(keys)
      counts = keep == :none ? records.tally : nil
      visited = Set.new
      records.reverse! if keep == :last
      mask = records.map { |record| counts ? counts.fetch(record) > 1 : !visited.add?(record) }
      keep == :last ? mask.reverse : mask
    end

    # Read a cell by its leaf row position and column name.
    def at(index, column)
      position = fields.index(column_name(column))
      polars_backend? ? polars_table.row(index)[position] : leaf_rows.fetch(index)[position]
    end

    # Map cells with a block. Optional return_types gives output types by name.
    def map_cells(return_types: {})
      return enum_for(__method__, return_types: return_types) unless block_given?

      types = return_types.to_h { |name, type| [column_name(name), type] }
      if polars_backend?
        expressions = fields.map do |name|
          dtype = native_dtype(types[name])
          Polars.col(name).map_elements(skip_nulls: false, return_dtype: dtype) { |value| yield value }
        end
        return table_result(polars_table.select(expressions))
      end

      output = leaf_rows.map do |record|
        fields.zip(record).map do |name, value|
          mapped = yield value
          types.key?(name) ? cast_cell(mapped, types[name], true) : mapped
        end
      end
      table_result(output)
    end

    # Apply a callable to the dataframe as a step in a Ruby pipeline.
    def pipe(callable = nil, *args, **options, &block)
      (callable || block).call(self, *args, **options)
    end

    private

    def polars_backend?
      backend == :polars
    end

    def leaf_rows
      row? ? [values] : rows
    end

    def copy_leaf_table
      table_result(polars_backend? ? polars_table : leaf_rows, preserve: true)
    end

    def column_name(value)
      infos.fetch(get_field(value)).name
    end

    def column_names(subset)
      subset.nil? ? fields : Array(subset).flatten.map { |name| column_name(name) }
    end

    def project_rows(names)
      positions = names.map { |name| fields.index(name) }
      leaf_rows.map { |row| row.values_at(*positions) }
    end

    def table_result(data, names: fields, preserve: false, source_names: {})
      builder = preserve ? self.class : DataFrame
      metadata = infos.values.to_h { |info| [info.name, info.to_h] }
      source_names.each { |output, input| metadata[output] = infos.fetch(get_field(input)).to_h }
      builder.from_table(data, names: names, backend: backend, schema_options: metadata)
    end

    def native_value(value)
      case value
      when Expression then value.to_polars
      when Polars::Expr, Polars::Series then value
      when Array then Polars::Series.new('', value, strict: false)
      else Polars.lit(value)
      end
    end

    def native_expressions(values)
      values.to_h do |name, value|
        value = each_row(named: true).map(&value) if value.respond_to?(:call)
        [name.to_s, native_value(value)]
      end
    end

    def projection_expression(item, alias_output: false)
      case item
      when Expression
        expression = item.to_polars
        item.name && alias_output ? expression.alias(item.name) : expression
      when String, Symbol, Integer then Polars.col(column_name(item))
      else item
      end
    end

    def named_projection(selectors, named, keep_names: true)
      expressions = selectors.flatten.map do |item|
        if item.is_a?(Expression)
          raise ArgumentError, 'name the expression with as' unless item.name

          [item.name, item]
        elsif keep_names
          name = column_name(item)
          [name, DataFrame.col(name)]
        else
          raise ArgumentError, 'use a named expression when adding a column'
        end
      end
      expressions.concat(named.map { |name, value| [name.to_s, value] })
      raise ArgumentError, 'duplicate output names' if expressions.map(&:first).uniq.size != expressions.size

      expressions.to_h
    end

    def evaluate_cell(value, record)
      if defined?(Polars::Expr) && value.is_a?(Polars::Expr)
        raise ArgumentError, 'use DataFrame.col for a portable expression'
      end

      case value
      when Expression then value.evaluate(record)
      else value.respond_to?(:call) ? value.call(record) : value
      end
    end

    def sort_options(value, size)
      return Array.new(size, value) unless value.is_a?(Array)
      raise ArgumentError, 'sort options must match the number of keys' unless value.size == size

      value
    end

    def compare_cells(left, right, descending, nulls_last)
      if left.nil? || right.nil?
        return 0 if left.nil? && right.nil?

        return left.nil? == nulls_last ? 1 : -1
      end
      comparison = left <=> right
      raise ArgumentError, "incomparable values #{left.inspect} and #{right.inspect}" if comparison.nil?

      descending ? -comparison : comparison
    end

    def native_dtype(type)
      return if type.nil?

      { Integer => Polars::Int64, Float => Polars::Float64, String => Polars::String,
        TrueClass => Polars::Boolean, FalseClass => Polars::Boolean,
        Date => Polars::Date, Time => Polars::Datetime }.fetch(type, type)
    end

    def cast_cell(value, type, strict)
      return nil if value.nil?

      case type.name
      when 'Integer' then Integer(value)
      when 'Float' then Float(value)
      when 'String' then value.to_s
      when 'Date' then value.is_a?(Date) ? value : Date.parse(value.to_s)
      when 'TrueClass', 'FalseClass'
        return value if value == true || value == false
        return !value.zero? if value.is_a?(Numeric)

        raise ArgumentError, 'expected a boolean or number'
      else
        return value if value.is_a?(type)

        raise ArgumentError, "unsupported type #{type}"
      end
    rescue ArgumentError, TypeError, RangeError
      raise if strict

      nil
    end
  end

  extend TableOperations::Constructors
  include TableOperations
end
