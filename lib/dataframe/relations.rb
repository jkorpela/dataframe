# frozen_string_literal: true

#--
###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : relations.rb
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
#++

class DataFrame
  # Joins, stacking, and reshaping of leaf records.
  module TableRelations
    # Join two frames using one or more keys. Supports inner, left, right,
    # full, semi, anti, and cross joins, with optional null-key matching.
    def join(other, on: nil, left_on: nil, right_on: nil, how: :inner, suffix: '_right',
             nulls_equal: false, validate: :'m:m')
      raise ArgumentError, 'join requires a dataframe' unless other.is_a?(DataFrame)

      how = how.to_sym
      how = :full if how == :outer
      unless %i[inner left right full semi anti cross].include?(how)
        raise ArgumentError, "unknown join type #{how}"
      end
      if on && (left_on || right_on)
        raise ArgumentError, 'use on or paired left_on and right_on keys'
      end

      if how == :cross
        raise ArgumentError, 'cross joins have no keys' if on || left_on || right_on

        left_keys = right_keys = []
      else
        left_keys = Array(left_on || on || (fields & other.fields)).map { |key| column_name(key) }
        right_keys = Array(right_on || on || (fields & other.fields)).map { |key| other.send(:column_name, key) }
        raise ArgumentError, 'join keys must be paired' if left_keys.empty? || left_keys.size != right_keys.size
      end
      validate = validate.to_s
      unless %w[m:m 1:m m:1 1:1].include?(validate)
        raise ArgumentError, 'invalid join cardinality'
      end

      if how == :right
        right = other.backend == backend ? other : DataFrame.from_table(other.to_dicts, names: other.fields, backend: backend)
        return right.join(self, left_on: right_keys, right_on: left_keys, how: :left, suffix: suffix,
                                nulls_equal: nulls_equal, validate: validate.reverse)
      end
      if polars_backend?
        return table_result(polars_table.join(other.to_polars, how: 'cross', suffix: suffix)) if how == :cross

        arguments = { left_on: left_keys, right_on: right_keys, how: how.to_s, suffix: suffix,
                      nulls_equal: nulls_equal, validate: validate, coalesce: true,
                      maintain_order: 'left_right' }
        return table_result(polars_table.join(other.to_polars, **arguments))
      end

      ruby_join(other, left_keys, right_keys, how, suffix, nulls_equal, validate)
    end
    alias merge join

    # Append the leaf rows of another dataframe with the same columns.
    def vstack(other)
      raise ArgumentError, 'vertical stacking requires identical column names' unless fields == other.fields

      data = polars_backend? ? polars_table.vstack(other.to_polars) : leaf_rows + other.send(:leaf_rows)
      table_result(data, preserve: true)
    end

    # Add the columns of another frame side by side.
    def hstack(other)
      if height != other.height || !(fields & other.fields).empty?
        raise ArgumentError, 'horizontal stacking requires equal row counts and distinct names'
      end

      data = if polars_backend?
               polars_table.hstack(other.to_polars.get_columns)
             else
               leaf_rows.zip(other.send(:leaf_rows)).map { |left, right| left + right }
             end
      table_result(data, names: fields + other.fields)
    end

    # Split rows into independent frames by key. With as_dict: true, return
    # a hash keyed by arrays of grouping values.
    def partition_by(*keys, maintain_order: true, include_key: true, as_dict: false)
      keys = column_names(keys)
      raise ArgumentError, 'specify at least one partition key' if keys.empty?

      if polars_backend?
        parts = polars_table.partition_by(keys, maintain_order: maintain_order, include_key: include_key,
                                               as_dict: as_dict)
        return as_dict ? parts.transform_values { |table| table_result(table) } :
                         parts.map { |table| table_result(table) }
      end

      positions = keys.map { |key| fields.index(key) }
      columns = include_key ? fields : fields - keys
      retained = columns.map { |name| fields.index(name) }
      parts = leaf_rows.group_by { |row| row.values_at(*positions) }.transform_values do |records|
        table_result(records.map { |row| row.values_at(*retained) }, names: columns)
      end
      as_dict ? parts : parts.values
    end

    # Convert wide columns into variable and value rows. Keep the index columns.
    def unpivot(on = nil, index: nil, variable_name: 'variable', value_name: 'value')
      id = index.nil? ? [] : column_names(index)
      measured = on.nil? ? fields - id : column_names(on)
      names = id + [variable_name.to_s, value_name.to_s]
      raise ArgumentError, 'unpivot output names must be distinct' if names.uniq.size != names.size

      if polars_backend?
        return table_result(polars_table.unpivot(measured, index: id, variable_name: names[-2], value_name: names[-1]))
      end

      records = to_dicts
      output = measured.flat_map do |field|
        records.map { |record| record.values_at(*id) + [field, record.fetch(field)] }
      end
      table_result(output, names: names)
    end

    # Pandas-style names for unpivot, with Ruby keyword arguments.
    def melt(id_vars: nil, value_vars: nil, var_name: 'variable', value_name: 'value')
      unpivot(value_vars, index: id_vars, variable_name: var_name, value_name: value_name)
    end

    # Turn the distinct values of one column into new column names.
    # Repeated cells require a reducer such as :sum, :mean, or :first.
    def pivot(on = nil, index: nil, values:, columns: nil, aggregate_function: nil, sort_columns: false)
      category = column_name(on || columns)
      measure = column_name(values)
      keys = index.nil? ? fields - [category, measure] : column_names(index)
      raise ArgumentError, 'pivot requires one or more index columns' if keys.empty?

      reducer = aggregate_function&.to_sym
      if reducer && !%i[first last sum min max mean median len].include?(reducer)
        raise ArgumentError, "unsupported pivot reducer #{reducer}"
      end
      if polars_backend?
        return table_result(polars_table.pivot(category, index: keys, values: measure,
                                               aggregate_function: reducer&.to_s, sort_columns: sort_columns))
      end

      records = to_dicts
      categories = records.map { |record| record[category] }.uniq
      categories.sort_by! { |value| pivot_label(value) } if sort_columns
      names = keys + categories.map { |value| pivot_label(value) }
      raise ArgumentError, 'pivot output names must be distinct' if names.uniq.size != names.size

      output = records.group_by { |record| record.values_at(*keys) }.map do |key, group|
        buckets = group.group_by { |record| record[category] }
        key + categories.map do |column|
          cells = buckets.fetch(column, []).map { |record| record[measure] }
          if reducer
            reduction_value(reducer, cells.map { |cell| [cell] }, 0) unless cells.empty?
          else
            raise ArgumentError, 'pivot has repeated cells; choose an aggregate_function' if cells.size > 1

            cells.first
          end
        end
      end
      table_result(output, names: names)
    end

    # A pivot table with an arithmetic mean by default.
    def pivot_table(values:, index:, columns:, aggregate_function: :mean)
      pivot(columns, index: index, values: values, aggregate_function: aggregate_function)
    end

    # Expand list columns. List lengths must agree for each input row.
    def explode(*columns, empty_as_null: true, keep_nulls: true)
      names = column_names(columns)
      raise ArgumentError, 'specify at least one list column' if names.empty?
      if polars_backend?
        return table_result(polars_table.explode(names, empty_as_null: empty_as_null, keep_nulls: keep_nulls))
      end

      positions = names.map { |name| fields.index(name) }
      output = leaf_rows.flat_map do |record|
        lists = record.values_at(*positions).map do |value|
          if value.nil?
            keep_nulls ? [nil] : []
          elsif !value.is_a?(Array)
            raise ArgumentError, 'explode requires list columns'
          elsif value.empty? && empty_as_null
            [nil]
          else
            value
          end
        end
        raise ArgumentError, 'list lengths must agree' if lists.map(&:size).uniq.size != 1

        lists.transpose.map do |elements|
          row = record.dup
          positions.zip(elements) { |position, value| row[position] = value }
          row
        end
      end
      table_result(output)
    end

    # Swap rows and columns. Include original column names with include_header.
    def transpose(include_header: false, header_name: 'column', column_names: nil)
      if polars_backend?
        return table_result(polars_table.transpose(include_header: include_header, header_name: header_name,
                                                   column_names: column_names))
      end

      names = column_names || Array.new(height) { |index| "column_#{index}" }
      raise ArgumentError, 'transpose names must match the row count' unless names.size == height

      vectors = to_columns.values
      if include_header
        vectors = fields.zip(vectors).map { |name, cells| [name] + cells }
        names = [header_name] + names
      end
      table_result(vectors, names: names)
    end

    # n rows with the largest values in the selected columns.
    def n_largest(n, *keys)
      sort(*keys, descending: true, nulls_last: true).head(n)
    end
    alias nlargest n_largest

    # n rows with the smallest values in the selected columns.
    def n_smallest(n, *keys)
      sort(*keys, nulls_last: true).head(n)
    end
    alias nsmallest n_smallest

    private

    def pivot_label(value)
      value.nil? ? 'null' : value.to_s
    end

    def ruby_join(other, left_keys, right_keys, how, suffix, nulls_equal, validate)
      left_records = leaf_rows
      right_records = other.send(:leaf_rows)
      right_fields = other.fields
      left_index = left_keys.map { |key| fields.index(key) }
      right_index = right_keys.map { |key| right_fields.index(key) }
      right_extras = how == :cross ? right_fields : right_fields - right_keys
      right_positions = right_extras.map { |name| right_fields.index(name) }
      extra_names = right_extras.map { |name| fields.include?(name) ? "#{name}#{suffix}" : name }
      names = %i[semi anti].include?(how) ? fields : fields + extra_names
      raise ArgumentError, 'join output column names collide; choose another suffix' if names.uniq.size != names.size

      lookup = Hash.new { |table, key| table[key] = [] }
      right_records.each_with_index do |record, index|
        key = record.values_at(*right_index)
        lookup[key] << index if nulls_equal || !key.include?(nil)
      end
      if validate[-1] == '1' && lookup.any? { |_, occurrences| occurrences.size > 1 }
        raise ArgumentError, 'join keys must be unique on the right'
      end
      left_seen = Set.new
      matched = Set.new
      output = left_records.flat_map do |record|
        key = record.values_at(*left_index)
        usable = nulls_equal || !key.include?(nil)
        if usable && validate[0] == '1' && !left_seen.add?(key)
          raise ArgumentError, 'join keys must be unique on the left'
        end
        matches = usable ? lookup.fetch(key, []) : []
        case how
        when :semi then matches.empty? ? [] : [record]
        when :anti then matches.empty? ? [record] : []
        else
          if matches.empty?
            %i[left full].include?(how) ? [record + Array.new(right_positions.size)] : []
          else
            matched.merge(matches) if how == :full
            matches.map { |index| record + right_records[index].values_at(*right_positions) }
          end
        end
      end
      if how == :full
        right_records.each_with_index do |record, index|
          next if matched.include?(index)

          missing = Array.new(fields.size)
          left_index.zip(right_index) { |left, right| missing[left] = record[right] }
          output << missing + record.values_at(*right_positions)
        end
      end
      table_result(output, names: names)
    end
  end

  include TableRelations
end
