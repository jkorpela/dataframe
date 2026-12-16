# frozen_string_literal: true

#--
###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : statistics.rb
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
  # Missing-data operations, reductions, and transformations of ordered columns.
  module TableStatistics
    AGGREGATIONS = {
      sum: :sum, min: :min, max: :max, count: :count, len: :len,
      avg: :mean, average: :mean, mean: :mean, median: :median,
      var: :var, variance: :var, std: :std, stddev: :std,
      sumsq: :sumsq, first: :first, last: :last, product: :product,
      distinct_count: :distinct_count, n_unique: :distinct_count,
      nunique: :distinct_count
    }.freeze

    # Arithmetic mean for a field, or a single-row frame of column means.
    def mean(field = nil)
      return value(:mean) if field.nil? && has_field?(:mean)

      avg(field)
    end

    # Product for a field, or a single-row frame of column products.
    def product(field = nil)
      return value(:product) if field.nil? && has_field?(:product)
      return whole_column_reduction(:product) if field.nil?

      name = column_name(field)
      if polars_backend?
        return polars_table.select(Polars.col(name).product).row(0).first
      end

      cells = row? ? [col(name)] : col(name)
      cells.compact.reduce(1, :*)
    end
    alias prod product

    # Number of distinct rows for the selected keys.
    def n_unique(subset: nil)
      keys = column_names(subset)
      return polars_table.n_unique(subset: keys) if polars_backend?

      project_rows(keys).uniq.size
    end
    alias nunique n_unique

    # Number of null values per column as a single-row dataframe.
    def null_count
      return table_result(polars_table.null_count) if polars_backend?

      table_result([to_columns.values.map { |cells| cells.count(&:nil?) }])
    end

    # Remove rows containing nulls in any selected column.
    def drop_nulls(subset: nil)
      drop_incomplete(column_names(subset), :nil?, :drop_nulls)
    end

    # Remove rows containing NaN in any selected column.
    def drop_nans(subset: nil)
      names = column_names(subset).select { |name| float_column?(name) }
      return copy_leaf_table if names.empty?

      drop_incomplete(names, :nan_cell?, :drop_nans)
    end

    # Remove rows with either nil or NaN in selected columns.
    def drop_missing(subset: nil)
      drop_nulls(subset: subset).drop_nans(subset: subset)
    end
    alias dropna drop_missing

    # Fill nulls with a value or with forward, backward, minimum, maximum,
    # mean, zero, or one. The limit applies to forward and backward filling.
    def fill_null(value = nil, strategy: nil, limit: nil)
      strategy = strategy&.to_s
      unless [nil, 'forward', 'backward', 'min', 'max', 'mean', 'zero', 'one'].include?(strategy)
        raise ArgumentError, 'unknown fill strategy'
      end
      if !value.nil? && strategy
        raise ArgumentError, 'provide a value or a fill strategy'
      end
      if limit && (!%w[forward backward].include?(strategy) || limit.negative?)
        raise ArgumentError, 'limit requires forward or backward filling and must be nonnegative'
      end
      return table_result(polars_table.fill_null(value, strategy: strategy, limit: limit)) if polars_backend?

      vectors = to_columns.map do |name, cells|
        type = infos.fetch(get_field(name)).type
        fill_column(cells, type, value, strategy, limit)
      end
      table_result(vectors.transpose)
    end

    # Fill NaN cells in floating-point columns.
    def fill_nan(value)
      return table_result(polars_table.fill_nan(value)) if polars_backend?

      table_result(leaf_rows.map { |record| record.map { |cell| nan_cell?(cell) ? value : cell } })
    end

    # Fill both null and NaN using a scalar.
    def fill_missing(value)
      filled = fill_null(value)
      value.is_a?(Numeric) || value.nil? ? filled.fill_nan(value) : filled
    end
    alias fillna fill_missing

    # Propagate the previous present value through nulls.
    def forward_fill(limit: nil)
      fill_null(strategy: :forward, limit: limit)
    end
    alias ffill forward_fill

    # Propagate the next present value back through nulls.
    def backward_fill(limit: nil)
      fill_null(strategy: :backward, limit: limit)
    end
    alias bfill backward_fill

    # Return a boolean dataframe indicating nil or NaN in each cell.
    def missing?
      if polars_backend?
        expressions = fields.map do |name|
          cell = Polars.col(name)
          test = cell.is_null
          test = test | cell.is_nan.fill_null(false) if float_column?(name)
          test.alias(name)
        end
        return table_result(polars_table.select(expressions))
      end

      table_result(leaf_rows.map { |record| record.map { |cell| cell.nil? || nan_cell?(cell) } })
    end
    alias isna missing?

    # Compute named reductions as a one-row dataframe.
    #
    #   df.agg(total: [:units, :sum], typical: [:price, :median])
    #   df.agg(units: :sum)
    def agg(mapping = nil, **named)
      aggregate_by_columns([], (mapping || {}).merge(named), maintain_order: true)
    end

    # Return a flat grouping for use with agg, count, or len. The existing
    # by method still builds expandable groups. Block-only group_by is Enumerable.
    def group_by(*keys, maintain_order: true, &block)
      return super(&block) if keys.empty?
      raise ArgumentError, 'provide group columns or a block' if block

      GroupedTable.new(self, keys.flatten.map { |key| column_name(key) }, maintain_order)
    end
    alias groupby group_by

    # Count rows by distinct key values, optionally returning proportions.
    def value_counts(*keys, normalize: false, sort: true, name: nil)
      keys = fields if keys.empty?
      count_name = (name || (normalize ? 'proportion' : 'count')).to_s
      result = group_by(*keys).len(name: count_name)
      if normalize && height.positive?
        result = result.with_columns(**{ count_name => DataFrame.col(count_name) / height })
      end
      sort ? result.sort(count_name, descending: true) : result
    end

    # Return a quantile for one column, or one row of numeric quantiles.
    def quantile(probability, field = nil, interpolation: :nearest)
      raise ArgumentError, 'probability must be between zero and one' unless (0..1).cover?(probability)
      interpolation = interpolation.to_sym
      unless %i[nearest lower higher midpoint linear].include?(interpolation)
        raise ArgumentError, 'unknown quantile interpolation'
      end

      names = field ? [column_name(field)] : numeric_columns
      if polars_backend?
        result = polars_table.select(names.map do |name|
          Polars.col(name).quantile(probability, interpolation: interpolation.to_s)
        end)
        return field ? result.row(0).first : table_result(result)
      end

      result = names.map { |name| quantile_value(col(name), probability, interpolation) }
      field ? result.first : table_result([result], names: names)
    end

    # Return the leaf columns' descriptive statistics, using sample deviations.
    def describe(percentiles: [0.25, 0.5, 0.75], interpolation: :nearest)
      if polars_backend?
        return table_result(polars_table.describe(percentiles: percentiles, interpolation: interpolation.to_s))
      end

      fractions = percentiles.sort.uniq
      numeric = numeric_columns.to_set
      labels = %w[count null_count mean std min] + fractions.map { |q| "#{format('%g', q * 100)}%" } + ['max']
      vectors = fields.map do |name|
        cells = col(name)
        cells = [cells] if row?
        observed = cells.compact
        size = observed.size
        if numeric.include?(name)
          mean = observed.sum.fdiv(size) if size.positive?
          std = Math.sqrt(observed.sum { |x| (x - mean)**2 }.fdiv(size - 1)) if size > 1
          values = [size, cells.size - size, mean, std, observed.min] +
                   fractions.map { |q| quantile_value(observed, q, interpolation.to_sym) } + [observed.max]
          values.map { |value| value&.to_f }
        else
          strings = observed.all? { |value| value.is_a?(String) }
          [size.to_s, (cells.size - size).to_s, nil, nil, strings ? observed.min : nil] +
            Array.new(fractions.size) + [strings ? observed.max : nil]
        end
      end
      table_result(([labels] + vectors).transpose, names: ['statistic'] + fields)
    end

    # Shift selected columns by periods, filling new positions with nil by default.
    def shift(periods = 1, subset: nil, fill_value: nil)
      transform_ordered(column_names(subset), ->(column) { column.shift(periods, fill_value: fill_value) }) do |cells|
        cells.each_index.map do |index|
          source = index - periods
          source.between?(0, cells.size - 1) ? cells[source] : fill_value
        end
      end
    end

    # Subtract the value periods rows earlier in each selected numeric column.
    def diff(periods = 1, subset: nil)
      lagged_difference(periods, subset, false)
    end

    # Return fractional change from periods rows earlier, preserving missing values.
    def pct_change(periods = 1, subset: nil)
      lagged_difference(periods, subset, true)
    end

    # Rank values, averaging tied positions by default. Missing values stay nil.
    def rank(subset: nil, method: :average, descending: false)
      method = method.to_sym
      unless %i[average min max dense ordinal].include?(method)
        raise ArgumentError, 'unknown rank method'
      end

      native = ->(column) { column.rank(method: method.to_s, descending: descending) }
      transform_ordered(column_names(subset), native) do |cells|
        positions = cells.each_index.reject { |index| cells[index].nil? }
        positions.sort! { |a, b| compare_cells(cells[a], cells[b], descending, true).nonzero? || a <=> b }
        rankings = Array.new(cells.size)
        offset = 0
        positions.chunk { |index| cells[index] }.each_with_index do |(_, tied), dense|
          first = offset + 1
          offset += tied.size
          tied.each_with_index do |index, order|
            rankings[index] = case method
                              when :average then (first + offset).fdiv(2)
                              when :min then first
                              when :max then offset
                              when :dense then dense + 1
                              when :ordinal then first + order
                              end
          end
        end
        rankings
      end
    end

    # Linearly interpolate interior nulls in the selected numeric columns.
    def interpolate(subset: nil)
      names = subset.nil? ? numeric_columns : column_names(subset)
      transform_ordered(names, ->(column) { column.interpolate }) do |cells|
        result = cells.map { |cell| cell&.to_f }
        left = nil
        cells.each_index do |right|
          next if cells[right].nil?

          if left && right - left > 1
            step = (cells[right] - cells[left]).fdiv(right - left)
            ((left + 1)...right).each { |i| result[i] = cells[left] + (i - left) * step }
          end
          left = right
        end
        result
      end
    end

    # Replace values using a per-column hash of old and new values.
    def replace(mapping = nil, **named)
      specifications = (mapping || {}).merge(named).to_h do |name, substitutions|
        raise ArgumentError, 'replacement rules must be hashes' unless substitutions.is_a?(Hash)

        [column_name(name), substitutions]
      end
      if polars_backend?
        expressions = specifications.map { |name, substitutions| Polars.col(name).replace(substitutions).alias(name) }
        return table_result(polars_table.with_columns(expressions))
      end

      output = leaf_rows.map do |record|
        fields.zip(record).map do |name, value|
          specifications.key?(name) ? specifications[name].fetch(value, value) : value
        end
      end
      table_result(output)
    end

    # Compute a cumulative sum of each selected numeric column.
    def cum_sum(subset: nil)
      transform_ordered(subset.nil? ? numeric_columns : column_names(subset), ->(column) { column.cum_sum }) do |cells|
        total = 0
        cells.map { |value| total += value unless value.nil? }
      end
    end
    alias cumsum cum_sum

    # Clip selected numeric columns to the given bounds.
    def clip(lower = nil, upper = nil, subset: nil)
      transform_ordered(subset.nil? ? numeric_columns : column_names(subset), ->(column) { column.clip(lower, upper) }) do |cells|
        cells.map do |value|
          next if value.nil?

          value = [lower, value].max unless lower.nil?
          value = [upper, value].min unless upper.nil?
          value
        end
      end
    end

    # Rolling sum over the preceding window, including the current row.
    def rolling_sum(window, subset: nil, min_samples: window)
      rolling_reduction(:rolling_sum, window, subset, min_samples)
    end

    # Rolling arithmetic mean over the preceding window.
    def rolling_mean(window, subset: nil, min_samples: window)
      rolling_reduction(:rolling_mean, window, subset, min_samples)
    end

    private

    def whole_column_reduction(operation)
      operation = :mean if operation == :avg
      if polars_backend?
        method = { distinct_count: nil, sumsq: nil }.fetch(operation, operation)
        if method
          options = %i[var std].include?(operation) ? { ddof: 0 } : {}
          return table_result(polars_table.public_send(method, **options))
        end
        expressions = fields.map do |name|
          dtype = polars_table.schema[name]
          if operation == :sumsq && !dtype.numeric?
            Polars.lit(nil).alias(name)
          else
            reducer_expression(Polars.col(name), operation, dtype).first.alias(name)
          end
        end
        return table_result(polars_table.select(expressions))
      end

      values = to_columns.map do |name, cells|
        observed = cells.compact
        type = infos.fetch(get_field(name)).type
        if %i[min max].include?(operation) && [TrueClass, FalseClass].include?(type)
          observed.public_send(operation) { |a, b| (a ? 1 : 0) <=> (b ? 1 : 0) }
        elsif %i[min max distinct_count].include?(operation) ||
              [Integer, Float].include?(type) || (!observed.empty? && observed.all? { |value| value.is_a?(Numeric) })
          reduction_value(operation, observed.map { |cell| [cell] }, 0)
        end
      end
      table_result([values])
    end

    def aggregate_by_columns(keys, mapping, maintain_order:)
      specifications = mapping.map do |name, value|
        if defined?(Polars::Expr) && value.is_a?(Polars::Expr)
          raise ArgumentError, 'Polars expressions require the Polars backend' unless polars_backend?

          next [name.to_s, nil, value]
        end

        column, operation = value.is_a?(Array) ? value : [name, value]
        operation = AGGREGATIONS.fetch(operation.to_sym) { raise ArgumentError, "unknown reducer #{operation}" }
        [name.to_s, operation == :len ? nil : column_name(column), operation]
      end
      names = keys + specifications.map(&:first)
      raise ArgumentError, 'aggregation names must be unique' if names.uniq.size != names.size
      raise ArgumentError, 'specify at least one aggregation' if specifications.empty?

      if polars_backend?
        table = polars_table
        schema = table.schema
        native = specifications.map do |name, column, operation|
          aggregate_expression(column, operation, schema).alias(name)
        end
        data = keys.empty? ? table.select(native) : table.group_by(keys, maintain_order: maintain_order).agg(native)
        return table_result(data)
      end

      positions = keys.map { |key| fields.index(key) }
      records = leaf_rows
      groups = keys.empty? ? { [] => records } : records.group_by { |record| record.values_at(*positions) }
      positions = specifications.map { |_, column, _| fields.index(column) }
      output = groups.map do |key, members|
        key + specifications.each_with_index.map do |(_, _, operation), index|
          column = positions[index]
          reduction_value(operation, members, column)
        end
      end
      table_result(output, names: names)
    end

    def aggregate_expression(column, operation, schema)
      return operation if operation.is_a?(Polars::Expr)
      return Polars.len if operation == :len

      expression = Polars.col(column)
      return expression.public_send(operation) if %i[first last product].include?(operation)

      reducer_expression(expression, operation, schema[column]).first
    end

    def reduction_value(operation, records, position)
      return records.size if operation == :len

      cells = records.map { |record| record[position] }
      return cells.public_send(operation) if %i[first last].include?(operation)
      return cells.compact.reduce(1, :*) if operation == :product

      reduce(operation == :mean ? :avg : operation, cells.compact)
    end

    def drop_incomplete(names, predicate, operation)
      return copy_leaf_table if names.empty?
      return table_result(polars_table.public_send(operation, subset: names), preserve: true) if polars_backend?

      positions = names.map { |name| fields.index(name) }
      output = leaf_rows.reject do |record|
        positions.any? { |index| predicate == :nil? ? record[index].nil? : nan_cell?(record[index]) }
      end
      table_result(output, preserve: true)
    end

    def nan_cell?(value)
      value.is_a?(Float) && value.nan?
    end

    def float_column?(name)
      if polars_backend?
        [Polars::Float32, Polars::Float64].include?(polars_table.schema[name])
      else
        infos.fetch(get_field(name)).type == Float || leaf_rows.any? { |row| nan_cell?(row[fields.index(name)]) }
      end
    end

    def fill_column(cells, type, value, strategy, limit)
      case strategy
      when 'forward', 'backward'
        reverse = strategy == 'backward'
        source = reverse ? cells.reverse : cells
        previous = nil
        distance = 0
        data = source.map do |cell|
          if cell.nil?
            distance += 1
            previous if limit.nil? || distance <= limit
          else
            distance = 0
            previous = cell
          end
        end
        return reverse ? data.reverse : data
      when 'min', 'max'
        value = cells.compact.public_send(strategy) if [Integer, Float, TrueClass, FalseClass].include?(type)
      when 'mean'
        observed = cells.compact
        value = observed.sum.fdiv(observed.size) if [Integer, Float].include?(type) && !observed.empty?
        value = value.to_i if type == Integer && value
      when 'zero' then value = 0 if [Integer, Float].include?(type)
      when 'one' then value = 1 if [Integer, Float].include?(type)
      end

      compatible = type.nil? || value.is_a?(type) ||
                   ([TrueClass, FalseClass].include?(type) && [true, false].include?(value)) ||
                   ([Integer, Float].include?(type) && value.is_a?(Numeric))
      compatible ? cells.map { |cell| cell.nil? ? value : cell } : cells
    end

    def numeric_columns
      if polars_backend?
        polars_table.schema.to_h.filter_map { |name, dtype| name if dtype.numeric? }
      else
        fields.select { |name| [Integer, Float].include?(infos.fetch(get_field(name)).type) }
      end
    end

    def quantile_value(cells, probability, interpolation)
      cells = Array(cells).compact.sort
      return if cells.empty?

      position = (cells.size - 1) * probability
      low = cells[position.floor]
      high = cells[position.ceil]
      case interpolation
      when :nearest then cells[position.round]
      when :lower then low
      when :higher then high
      when :midpoint then (low + high).fdiv(2)
      when :linear then low + (high - low) * (position - position.floor)
      end
    end

    def transform_ordered(names, native)
      return copy_leaf_table if names.empty?
      if polars_backend?
        return table_result(polars_table.with_columns(names.map { |name| native.call(Polars.col(name)).alias(name) }))
      end

      vectors = to_columns.map { |name, cells| names.include?(name) ? yield(cells) : cells }
      table_result(vectors.transpose)
    end

    def lagged_difference(periods, subset, relative)
      names = subset.nil? ? numeric_columns : column_names(subset)
      native = if relative
                 ->(column) { column / column.shift(periods) - 1 }
               else
                 ->(column) { column.diff(n: periods) }
               end
      transform_ordered(names, native) do |cells|
        cells.each_with_index.map do |value, index|
          source = index - periods
          next unless source.between?(0, cells.size - 1)

          prior = cells[source]
          next if value.nil? || prior.nil?

          relative ? value.fdiv(prior) - 1 : value - prior
        end
      end
    end

    def rolling_reduction(operation, window, subset, min_samples)
      unless window.positive? && min_samples.between?(1, window)
        raise ArgumentError, 'window and minimum sample size must be positive'
      end

      names = subset.nil? ? numeric_columns : column_names(subset)
      native = ->(column) { column.public_send(operation, window, min_samples: min_samples) }
      transform_ordered(names, native) do |cells|
        total = count = 0
        cells.each_with_index.map do |value, index|
          if index >= window && !(removed = cells[index - window]).nil?
            total -= removed
            count -= 1
          end
          unless value.nil?
            total += value
            count += 1
          end
          (operation == :rolling_sum ? total : total.fdiv(count)) if count >= min_samples
        end
      end
    end
  end

  # A flat group-by query. Unlike the expandable by tree, it returns one
  # result row per distinct group key when an aggregation is requested.
  class GroupedTable
    def initialize(frame, keys, maintain_order)
      @frame = frame
      @keys = keys
      @maintain_order = maintain_order
    end

    # Calculate named aggregates for each key.
    def agg(mapping = nil, **named)
      @frame.send(:aggregate_by_columns, @keys, (mapping || {}).merge(named), maintain_order: @maintain_order)
    end

    # Count the rows in each group.
    def len(name: 'len')
      agg(**{ name => [nil, :len] })
    end
    alias count len
  end

  include TableStatistics
end
