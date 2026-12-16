# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : polars.rb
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

# Subclass PolarsDataFrame and declare fields as in the Ruby dataframe.
# Pass rows or a Polars::DataFrame to new, then use by to build nested groups.
# to_polars returns a native table of all leaf rows, regardless of display state.
# Optional dtype: specifies a native Polars type for the field.
require 'polars'
require_relative 'core'

module PolarsDataFrameStorage
  NATIVE_TYPES = {
    Integer => Polars::Int64, Float => Polars::Float64, String => Polars::String,
    TrueClass => Polars::Boolean, FalseClass => Polars::Boolean,
    Date => Polars::Date, DateTime => Polars::Datetime, Time => Polars::Datetime
  }.freeze
  OPERATIONS = {
    sum: :sum, sumsq: :sumsq, min: :min, max: :max, count: :count,
    avg: :mean, average: :mean, mean: :mean, var: :var, variance: :var,
    std: :std, stddev: :std, median: :median, distinct_count: :distinct_count
  }.freeze
  WIDE_INTEGER = Polars::Decimal.new(38, 0).freeze
  INT64_RANGE = (-(2**63)...(2**63)).freeze

  # Row handles share a source table. An edit gives the affected row a new
  # source and invalidates the tables and summaries of its ancestor frames.
  Source = Struct.new(:table, :columns)
  TABLES = ObjectSpace::WeakKeyMap.new
  TOTALS = ObjectSpace::WeakKeyMap.new
  private_constant :NATIVE_TYPES, :OPERATIONS, :WIDE_INTEGER, :INT64_RANGE, :Source, :TABLES, :TOTALS

  def to_polars
    polars_table.clone
  end

  def values
    @source.table.row(@source_index) if row?
  end
  alias to_a values

  def rows
    row? ? values : polars_table.rows
  end
  alias cols rows

  def col(fields = nil)
    names = Array(fields).flatten.map { |field| infos.fetch(get_field(field)).name }
    return rows if names.empty?

    table = polars_table
    if names.one?
      series = table.get_column(names.first)
      row? ? series[0] : series.to_a
    else
      # Build the projection by position to allow requesting a column twice.
      columns = names.map { |name| table.get_column(name).to_a }
      projected = columns.transpose
      row? ? projected.first : projected
    end
  end

  def count(field = nil, &block)
    return super if block
    return polars_table.height if field.nil?

    native_stat(:count, field)
  end

  %i[sum sumsq min max avg var std median distinct_count].each do |operation|
    define_method(operation) do |field = nil|
      if field.nil? && respond_to?(:whole_column_reduction, true)
        whole_column_reduction(operation)
      else
        native_stat(OPERATIONS.fetch(operation), field)
      end
    end
  end

  def aggregate_values
    row? ? values : summarize_columns(infos.values)
  end

  def aggregate
    cells = aggregate_values
    result = self.class.new
    result.install_row(result.class.send(:table_from_rows, [cells], typed: false))
    result
  end

  # Both file formats store leaf rows. A loaded table can be grouped again.
  def save(filename, path: nil, indent: 0, separator: '|')
    file = path ? File.join(path, filename) : filename
    case File.extname(file)
    when '.txt' then super
    when '.parquet' then polars_table.write_parquet(file)
    else raise ArgumentError, 'PolarsDataFrame saves .txt or .parquet files'
    end
  end

  def self.included(base)
    base.extend(ClassMethods)
  end

  module ClassMethods
    def backend
      :polars
    end

    def load(filename, path: nil, **options)
      file = path ? File.join(path, filename) : filename
      case File.extname(file)
      when '.txt' then super(filename, path: path, **options)
      when '.parquet' then Polars.read_parquet(file)
      else raise ArgumentError, 'PolarsDataFrame loads .txt or .parquet files'
      end
    end

    private

    def native_schema
      infos.values.to_h { |info| [info.name, info.dtype || NATIVE_TYPES[info.type]] }
    end

    def table_from_rows(rows, typed: true)
      unless rows.all? { |row| row.size == fields.size }
        raise ArgumentError, "expected #{fields.size} values in each row"
      end

      if fields.empty?
        raise ArgumentError, 'declare fields before adding rows' unless rows.empty?

        return Polars::DataFrame.new
      end

      schema = if typed
                 native_schema
               else
                 fields.zip(rows.first).to_h do |name, value|
                   wide = value.is_a?(Integer) && !INT64_RANGE.cover?(value)
                   [name, wide ? Polars::Int128 : nil]
                 end
               end
      columns = rows.empty? ? fields.map { [] } : rows.transpose
      series = fields.zip(columns).map do |name, values|
        dtype = schema[name]
        Polars::Series.new(name, values, dtype: dtype, strict: !dtype.nil?)
      end
      Polars::DataFrame.new(series)
    end
  end

  protected

  def read_cell(symbol)
    @source.columns.fetch(symbol)[@source_index]
  end

  def store_cell(symbol, value)
    cells = row? ? values : Array.new(fields.size)
    cells[field_symbols.index(symbol)] = value
    store_row(cells)
  end

  def store_row(cells)
    set_location(make_source(self.class.send(:table_from_rows, [cells])), 0)
  end

  def install_row(table)
    set_location(make_source(table), 0)
  end

  def set_location(source, index)
    @source = source
    @source_index = index
    @initialized = @row = true
  end

  def source_location
    [@source, @source_index]
  end

  private

  def initialize_argument(arg, separator)
    arg.is_a?(Polars::DataFrame) ? copy_frame(arg) : super
  end

  def copy_frame(frame)
    return super unless frame.is_a?(Polars::DataFrame)

    unless frame.columns.sort == fields.sort
      raise ArgumentError, "expected Polars columns #{fields.inspect}, got #{frame.columns.inspect}"
    end

    table = frame.select(fields)
    types = self.class.send(:native_schema).compact
    mount_table(types.empty? ? table : table.cast(types))
  end

  def initialize_children(children)
    rows = children.compact
    return super unless rows.all? { |row| plain_row?(row) }

    mount_table(self.class.send(:table_from_rows, rows.map { |row| positional_cells(row) }))
  end

  def plain_row?(row)
    return true if row.is_a?(Hash) || row.is_a?(OpenStruct)
    return false unless row.is_a?(Array) && !row.empty?

    first = row.first
    !(first.is_a?(Array) || first.is_a?(Hash) || first.is_a?(OpenStruct) || first.is_a?(DataFrame))
  end

  def positional_cells(row)
    return row if row.is_a?(Array)

    cells = row.to_h.to_h { |field, value| [get_field(field), value] }
    field_symbols.map { |symbol| cells[symbol] }
  end

  def mount_table(table)
    source = make_source(table)
    table.height.times do |index|
      row = self.class.new
      row.set_location(source, index)
      attach_child(row)
    end
    TABLES[self] = table
    @initialized = true
  end

  def make_source(table)
    Source.new(table, field_symbols.zip(table.get_columns).to_h.freeze).freeze
  end

  def validate_child(child)
    unless child.is_a?(PolarsDataFrameStorage)
      raise ArgumentError, 'expected a PolarsDataFrame child'
    end

    super
  end

  def invalidate_summaries(field = nil)
    super
    each_ancestor do |frame|
      TABLES.delete(frame)
      TOTALS.delete(frame)
    end
  end

  def polars_table
    return @source.table.slice(@source_index, 1) if row?

    TABLES[self] ||= collect_tables
  end

  def collect_tables
    parts = []
    source = nil
    indices = []
    each_leaf do |row|
      next_source, index = row.source_location
      unless source.equal?(next_source)
        parts << take_rows(source.table, indices) if source
        source = next_source
        indices = []
      end
      indices << index
    end
    parts << take_rows(source.table, indices) if source

    case parts.size
    when 0 then self.class.send(:table_from_rows, [])
    when 1 then parts.first
    else
      dtypes = parts.first.dtypes
      how = parts.all? { |part| part.dtypes == dtypes } ? 'vertical' : 'vertical_relaxed'
      Polars.concat(parts, how: how, rechunk: false)
    end
  end

  def take_rows(table, indices)
    start = indices.first
    if indices.each_with_index.all? { |index, position| index == start + position }
      indices.size == table.height ? table : table.slice(start, indices.size)
    else
      table.gather(indices)
    end
  end

  def summarize(_symbol, info)
    summarize_columns([info]).first
  end

  def summarize_columns(columns)
    return [] if columns.empty?

    cache = TOTALS[self] ||= {}.compare_by_identity
    pending = columns.reject { |info| cache.key?(info) }
    unless pending.empty?
      table = polars_table
      schema = table.schema
      native = pending.filter_map do |info|
        expression, integer = summary_expression(info, schema)
        [info, expression.alias(info.name), integer] if expression
      end
      unless native.empty?
        selected = table.select(native.map { |_, expression, _| expression })
        raise ArgumentError, 'a summary expression must return one row' unless selected.height == 1

        selected.row(0).zip(native).each do |value, (info, _, integer)|
          cache[info] = integer ? value.to_i : value
        end
      end
    end

    columns.map { |info| cache.fetch(info) { custom_summary(info) } }
  end

  def summary_expression(info, schema)
    column = Polars.col(info.name)
    rule = aggregation_rule(info)
    return [rule, false] if rule.is_a?(Polars::Expr)
    return [common_value_expression(column, info), false] if rule.nil?
    return [nil, false] if rule.respond_to?(:call)

    operation = OPERATIONS[rule.to_sym]
    operation ? reducer_expression(column, operation, schema[info.name]) : [nil, false]
  end

  def aggregation_rule(info)
    info.aggregator || (:sum if info.aggregatable)
  end

  def common_value_expression(column, info)
    fallback = Polars.lit("Multi#{info.name.capitalize}") if info.type == String
    Polars.when(column.n_unique <= 1).then(column.first).otherwise(fallback)
  end

  def custom_summary(info)
    rule = aggregation_rule(info)
    return rule.call(polars_table.get_column(info.name).each) if rule.respond_to?(:call)

    send(rule, info.sym)
  end

  def native_stat(operation, field)
    name = infos.fetch(get_field(field)).name
    table = polars_table
    expression, integer = reducer_expression(Polars.col(name), operation, table.schema[name])
    result = table.select(expression).row(0).first
    integer ? result.to_i : result
  end

  def reducer_expression(column, operation, dtype)
    integer = dtype.integer?
    case operation
    when :sum, :sumsq
      input = integer ? column.cast(WIDE_INTEGER) : column
      input = input * input if operation == :sumsq
      [input.sum.fill_null(0), integer]
    when :var, :std
      # Center integers before the native Float64 reduction so that, for
      # example, adjacent 17-digit integers still have nonzero variance.
      if integer
        wide = column.cast(WIDE_INTEGER)
        column = (wide - wide.drop_nulls.first).cast(Polars::Float64)
      end
      [column.public_send(operation, ddof: 0), false]
    when :distinct_count
      [column.drop_nulls.n_unique, false]
    else
      [column.public_send(operation), false]
    end
  end
end

class PolarsDataFrame < DataFrame
  include PolarsDataFrameStorage
end
