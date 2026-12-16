# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : core.rb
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

require 'csv'
require 'date'
require 'set'
require 'ostruct'
require 'stringio'

module DataFrameModule
  include Enumerable

  # Define a schema in a DataFrame subclass with field :name, type: ..., fmt: ...,
  # and an optional aggregator such as :sum, :avg, :min, :max or :count.
  # Group with frame.by(:country, :region, :city), then close a branch with frame[0].close.
  # visible_rows and the text renderers honor display state. col and count see all
  # leaf rows. Built-in reducers skip nil cells. Callable aggregators receive the
  # unfiltered column as an Enumerable. A column without a reducer shows the
  # shared value, a Multi label for conflicting text, or nil for other conflicts.
  # Weak references let selected or grouped frames share editable rows without
  # keeping their former parents alive. Runtime caches stay out of saved files.
  PARENTS = ObjectSpace::WeakKeyMap.new
  SUMMARIES = ObjectSpace::WeakKeyMap.new
  REDUCERS = {
    sum: :sum, sumsq: :sumsq, min: :min, max: :max, count: :count,
    avg: :avg, average: :avg, mean: :avg, var: :var, variance: :var, std: :std, stddev: :std,
    median: :median, distinct_count: :distinct_count
  }.freeze
  FORMAT_DIRECTIVE = /%([-+ #0]*)(\d*)(?:\.\d+)?[aAbBcdeEfgGiopsuxX]/
  private_constant :PARENTS, :SUMMARIES, :REDUCERS, :FORMAT_DIRECTIVE

  module DataFrameModuleClassMethods
    # Declare a column with its type, display format, and optional reducer.
    def field(name, options = {})
      name = name.to_s.dup
      raise ArgumentError, 'a column name must be nonempty and contain no NUL' if name.empty? || name.include?("\0")

      ordinary = /\A[a-zA-Z_]\w*\z/.match?(name) &&
                 !%w[collection initialized row closed source source_index].include?(name) &&
                 !name.start_with?('_dataframe_column_')
      symbol = ordinary ? :"@#{name}" : :"@_dataframe_column_#{name.unpack1('H*')}"
      format = options.fetch(:fmt, '%s').dup.freeze
      (@declared_fields ||= {})[symbol] =
        OpenStruct.new(options.merge(name: name.freeze, sym: symbol, fmt: format)).freeze
      clear_dataframe_schema
      symbol
    end

    def infos
      @infos ||= begin
        inherited = superclass.respond_to?(:infos) ? superclass.infos : {}
        inherited.merge(@declared_fields || {}).freeze
      end
    end

    # Column names in declaration order.
    def fields
      @fields ||= infos.values.map(&:name).freeze
    end

    def field_symbols
      @field_symbols ||= infos.keys.freeze
    end

    def fields_by_name
      @fields_by_name ||= infos.values.to_h { |info| [info.name, info.sym] }.freeze
    end

    def types
      infos.values.map(&:type)
    end

    def fmts
      @fmts ||= infos.values.map(&:fmt).freeze
    end

    def fmt
      @fmt ||= fmts.join(' | ').freeze
    end

    protected

    def clear_dataframe_schema
      @infos = @fields = @field_symbols = @fields_by_name = @fmts = @fmt = nil
      subclasses.each { |subclass| subclass.clear_dataframe_schema }
    end
  end

  def self.included(base)
    base.extend(DataFrameModuleClassMethods)
  end

  def fields
    self.class.fields
  end

  def field_symbols
    self.class.field_symbols
  end

  def infos
    self.class.infos
  end

  def types
    self.class.types
  end

  def fmts
    self.class.fmts
  end

  def fmt
    self.class.fmt
  end

  def get_field(field)
    symbol = case field
             when Integer then field_symbols[field] if field >= 0
             when String, Symbol
               if field.is_a?(Symbol) && infos.key?(field)
                 field
               else
                 names = self.class.fields_by_name
                 names[field.to_s] || names[field.to_s.delete_prefix('@')]
               end
             end
    return symbol if infos.key?(symbol)

    raise ArgumentError, "unknown field #{field.inspect} for #{self.class} (#{fields.join(', ')})"
  end

  def has_field?(field)
    get_field(field)
    true
  rescue ArgumentError
    false
  end

  # Update one cell in a leaf row and refresh the containing summaries.
  def set_field(field, value)
    symbol = get_field(field)
    raise ArgumentError, 'assign values to a row, or replace the frame with assign' if collection?

    changed_field = symbol if row?
    store_cell(symbol, value)
    @row = @initialized = true
    invalidate_summaries(changed_field)
    value
  end

  # Replace the frame contents with a single row of positional values.
  def assign(values)
    unless values.is_a?(Array) && values.size == field_symbols.size
      raise ArgumentError, "expected an array of #{field_symbols.size} values"
    end

    raise FrozenError, "can't modify frozen #{self.class}" if frozen?

    store_row(values)
    @collection.each { |child| PARENTS[child]&.delete(self) }
    @collection = []
    @row = @initialized = true
    invalidate_summaries
    nil
  end

  # Attach a dataframe with the same schema as an immediate child.
  def append(other)
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?

    validate_child(other)
    raise ArgumentError, 'appending this frame would create a cycle' if other.equal?(self) ||
      (!other.row? && has_ancestor?(other))

    # Convert a standalone row into a frame while keeping it as the first row.
    attach_child(new_row(values)) if row?
    attach_child(other)
    @row = false
    @initialized = true
    invalidate_summaries
    self
  end
  alias << append

  def +(other)
    self.class.new([self, other])
  end

  def initialized?
    @initialized
  end

  def row?
    # Older object files store no row flag.
    defined?(@row) ? @row : initialized? && @collection.empty?
  end

  def collection?
    !@collection.empty?
  end

  # Return a frozen snapshot of the immediate child references.
  def collection
    @collection.dup.freeze
  end

  def size
    @collection.size
  end

  def empty?
    @collection.empty?
  end

  def [](index)
    return value(index) if index.is_a?(String) || index.is_a?(Symbol)

    @collection[index]
  end
  alias row []

  # Iterate over the immediate children in their displayed tree order.
  def each(&block)
    return enum_for(__method__) unless block

    @collection.each(&block)
    self
  end

  def select(&block)
    return enum_for(__method__) unless block

    self.class.new(@collection.select(&block))
  end

  def sort(&block)
    self.class.new(@collection.sort(&block))
  end

  def <=>(other)
    values <=> other.values if other.is_a?(DataFrame) && row? && other.row?
  end

  def first(n = nil)
    n.nil? ? @collection.first : self.class.new(@collection.first(n))
  end

  def last(n = nil)
    n.nil? ? @collection.last : self.class.new(@collection.last(n))
  end

  def sample(n)
    self.class.new(@collection.sample(n))
  end

  # Open the group to show its visible descendants.
  def open
    @closed = false
    self
  end

  # Close the group to show one aggregate row.
  def close
    @closed = true
    self
  end

  # Switch a group's display state.
  def toggle
    closed? ? open : close
  end

  def open?
    !closed?
  end

  def closed?
    @closed == true
  end

  # Iterate over all data rows, including rows under closed groups.
  def each_leaf
    return enum_for(__method__) unless block_given?

    walk_rows(visible: false) { |row| yield row }
    self
  end

  # Iterate over visible detail rows and aggregate rows.
  def each_visible_row
    return enum_for(__method__) unless block_given?

    walk_rows(visible: true) { |frame| yield(frame.row? ? frame : frame.aggregate) }
    self
  end

  # Return the visible detail and summary rows as arrays.
  def visible_rows
    rows = []
    walk_rows(visible: true) { |frame| rows << frame.aggregate_values }
    rows
  end

  def ungroup_recursive
    each_leaf.to_a
  end

  # Build nested groups, one level per field. The new root starts open.
  def group(*fields, closed: false)
    self.class.new(grouped_rows(each_leaf, grouping_fields(fields), closed))
  end
  alias by group

  # Group consecutive rows inside each existing branch, preserving its state.
  def subgroup(*fields, closed: false)
    symbols = grouping_fields(fields)
    return self.class.new(grouped_rows([self], symbols, closed)) if row?

    # Build descendants before their parents and reuse results for shared frames.
    pending = [[self, false]]
    transformed = {}.compare_by_identity
    until pending.empty?
      frame, expanded = pending.pop
      next if transformed.key?(frame)

      if expanded
        transformed[frame] = frame.subgroup_rows(symbols, closed, transformed)
      else
        pending << [frame, true]
        frame.each_child_reverse { |child| pending << [child, false] unless child.row? }
      end
    end
    transformed.fetch(self)
  end

  # Read a cell on a row or the configured summary on a collection.
  def value(field)
    symbol = get_field(field)
    row? ? read_cell(symbol) : summarize(symbol, infos.fetch(symbol))
  end

  # Return the configured summary values in column order.
  def aggregate_values
    return values if row?

    infos.map { |symbol, info| summarize(symbol, info) }
  end

  # Return the configured summary as a single-row dataframe.
  def aggregate
    new_row(aggregate_values)
  end

  # Return positional values for a single row.
  def values
    field_symbols.map { |symbol| read_cell(symbol) } if row?
  end
  alias to_a values

  # Return a single row as a hash of column names and values.
  def to_h
    fields.zip(values).to_h if row?
  end

  # Return selected leaf columns in tree order, or a value from a single row.
  def col(fields = nil)
    symbols = Array(fields).flatten.map { |field| get_field(field) }
    return rows if symbols.empty?

    extract = if symbols.length == 1
                symbol = symbols.first
                ->(row) { row.read_cell(symbol) }
              else
                ->(row) { symbols.map { |symbol| row.read_cell(symbol) } }
              end
    row? ? extract.call(self) : each_leaf.map(&extract)
  end

  # Return all leaf rows in tree order, or the values of a single row.
  def rows
    row? ? values : each_leaf.map(&:values)
  end
  alias cols rows

  # Count leaf rows, present cells of a field, or rows accepted by a block.
  def count(field = nil, &block)
    return each_leaf.count(&block) if field.nil?
    raise ArgumentError, 'count accepts a field or a block' if block

    reduce(:count, field_values(get_field(field), skip_nil: true))
  end

  %i[sum sumsq min max avg var std median distinct_count].each do |operation|
    define_method(operation) do |field = nil|
      if field.nil? && respond_to?(:whole_column_reduction, true)
        whole_column_reduction(operation)
      else
        reduce(operation, field_values(get_field(field), skip_nil: true))
      end
    end
  end

  def method_missing(name, *args, &block)
    symbol = self.class.fields_by_name[name.to_s]
    return value(symbol) if args.empty? && !block && symbol

    super
  end

  def respond_to_missing?(name, include_private = false)
    self.class.fields_by_name.key?(name.to_s) || super
  end

  def header(comment: nil)
    title = infos.values.map { |info| format(text_format(info.fmt), info.name) }.join(' | ')
    comment.nil? ? title : "#{comment} #{title}"
  end

  def header_line(char = '-')
    char * header.length
  end

  # Format the visible rows. Ask for aggregate: true to print one grand total.
  def to_s(header: false, aggregate: false, aligned: true, separator: '|', show_title: nil)
    io = StringIO.new
    write_table(io, header: show_title.nil? ? header : show_title, aggregate: aggregate,
                aligned: aligned, separator: separator)
    io.string
  end

  # Write visible rows to an IO. Use io: nil to return the formatted string.
  def dump(header: true, aggregate: false, io: $stdout, crlf: true, limit: nil)
    target = io || StringIO.new
    write_table(target, header: header, aggregate: aggregate, aligned: true, separator: '|', limit: limit)
    target.puts if crlf
    target.string unless io
  end

  def save(filename, path: nil, indent: 0, separator: '|')
    file = path ? File.join(path, filename) : filename
    case File.extname(file)
    when '.txt'
      CSV.open(file, 'w', col_sep: separator) do |csv|
        csv << fields
        each_leaf { |row| csv << row.values }
      end
    when '.json'
      require 'oj'
      Oj.to_file(file, self, mode: :object, circular: true, indent: indent)
    when '.yaml', '.yml'
      require 'yaml'
      File.open(file, 'w') { |io| YAML.dump(self, io) }
    else
      raise ArgumentError, "unknown serializer for #{filename}"
    end
  end

  protected

  def read_cell(symbol)
    instance_variable_get(symbol)
  end

  def store_cell(symbol, value)
    instance_variable_set(symbol, snapshot_cell(value))
  end

  def store_row(values)
    cells = values.map { |value| snapshot_cell(value) }
    field_symbols.each_with_index { |symbol, index| instance_variable_set(symbol, cells[index]) }
  end

  def initialize_copy(other)
    super
    @collection = @collection.dup
    @collection.each { |child| register_parent(child) }
  end

  private

  def new_row(cells)
    self.class.new.tap { |row| row.assign(cells) }
  end

  def snapshot_cell(value)
    value.instance_of?(String) && !value.frozen? ? value.dup.freeze : value
  end

  def validate_child(child)
    return if child.is_a?(DataFrame) && (child.class == self.class || child.infos == infos)

    raise ArgumentError, "expected a dataframe with the #{self.class} schema"
  end

  def attach_child(child)
    @collection << child
    register_parent(child)
  end

  def register_parent(child)
    parents = PARENTS[child] ||= ObjectSpace::WeakMap.new
    parents[self] = true
  end

  def each_ancestor
    pending = [self]
    seen = {}.compare_by_identity
    until pending.empty?
      frame = pending.pop
      next if seen[frame]

      seen[frame] = true
      yield frame
      PARENTS[frame]&.each_key { |parent| pending << parent }
    end
  end

  def has_ancestor?(other)
    each_ancestor { |ancestor| return true if ancestor.equal?(other) }
    false
  end

  def invalidate_summaries(field = nil)
    return unless PARENTS.key?(self) || SUMMARIES.key?(self)

    each_ancestor do |frame|
      cache = SUMMARIES.delete(frame)
      next unless field && cache

      remaining = cache.dup
      remaining.delete(frame.infos[field])
      SUMMARIES[frame] = remaining unless remaining.empty?
    end
  end

  def walk_rows(visible:)
    stack = [self]
    until stack.empty?
      frame = stack.pop
      if frame.row? || (visible && frame.closed?)
        yield frame
      else
        frame.each_child_reverse { |child| stack << child }
      end
    end
  end

  protected def each_child_reverse(&block)
    @collection.reverse_each(&block)
  end

  def grouping_fields(fields)
    fields = fields.flatten
    raise ArgumentError, 'specify at least one grouping field' if fields.empty?

    fields.map { |field| get_field(field) }
  end

  def grouped_rows(rows, symbols, closed, level = 0)
    symbol = symbols.fetch(level)
    groups = rows.group_by { |row| row.read_cell(symbol) }
    ordered_keys(groups).map do |key|
      members = groups.fetch(key)
      members = grouped_rows(members, symbols, closed, level + 1) if level + 1 < symbols.size
      group = self.class.new(members)
      closed ? group.close : group
    end
  end

  def ordered_keys(groups)
    groups.keys.sort
  rescue ArgumentError
    groups.keys
  end

  protected def subgroup_rows(symbols, closed, transformed)
    children = @collection.slice_when { |left, right| left.row? != right.row? }.flat_map do |run|
      if run.first.row?
        grouped_rows(run, symbols, closed)
      else
        run.map { |child| transformed.fetch(child) }
      end
    end
    frame = self.class.new(children)
    closed? ? frame.close : frame
  end

  def field_values(symbol, skip_nil: false, &observe)
    Enumerator.new do |output|
      each_leaf do |row|
        cell = row.read_cell(symbol)
        next if skip_nil && cell.nil?

        observe&.call(cell)
        output << cell
      end
    end
  end

  def summarize(symbol, info)
    rule = info.aggregator || (:sum if info.aggregatable)
    return rule.call(field_values(symbol)) if rule.respond_to?(:call)

    operation = REDUCERS[rule&.to_sym]
    return send(rule, symbol) if rule && !operation

    cache = SUMMARIES[self] ||= {}.compare_by_identity
    return cache[info] if cache.key?(info)

    cacheable = true
    cells = field_values(symbol, skip_nil: !operation.nil?) do |cell|
      cacheable &&= stable_cell?(cell)
    end
    result = operation ? reduce(operation, cells) : common_value(cells, info)
    cache[info] = result if cacheable
    result
  end

  def stable_cell?(value)
    case value
    when NilClass, TrueClass, FalseClass, Integer, Float, Rational, Symbol then true
    when String then value.instance_of?(String) && value.frozen?
    else false
    end
  end

  def common_value(cells, info)
    first = true
    common = nil
    cells.each do |cell|
      if first
        common = cell
        first = false
      elsif common != cell
        return "Multi#{info.name.capitalize}".freeze if info.type == String
        return nil
      end
    end
    common
  end

  def reduce(operation, cells)
    case operation
    when :sum then cells.sum
    when :sumsq then cells.sum { |value| value**2 }
    when :min then cells.min
    when :max then cells.max
    when :count then cells.count
    when :distinct_count then cells.to_set.size
    when :median
      sorted = cells.sort
      n = sorted.size
      (sorted[(n - 1) / 2] + sorted[n / 2]).fdiv(2) unless n.zero?
    when :avg
      count = 0
      total = cells.sum do |value|
        count += 1
        value
      end
      total.fdiv(count) unless count.zero?
    when :var, :std
      variance = population_variance(cells)
      operation == :std && variance ? Math.sqrt(variance) : variance
    end
  end

  def population_variance(cells)
    count = 0
    origin = nil
    mean = squared_deviations = 0.0
    cells.each do |cell|
      origin ||= cell
      value = cell - origin
      count += 1
      delta = value - mean
      mean += delta.fdiv(count)
      squared_deviations += delta * (value - mean)
    end
    squared_deviations.fdiv(count) unless count.zero?
  end

  def text_format(pattern)
    pattern.gsub(FORMAT_DIRECTIVE) do
      flags, width = Regexp.last_match.captures
      "%#{'-' if flags.include?('-')}#{width}#{".#{width}" unless width.empty?}s"
    end
  end

  def write_table(io, header:, aggregate:, aligned:, separator:, limit: nil)
    raise ArgumentError, 'limit must be a nonnegative integer' if limit &&
      (!limit.is_a?(Integer) || limit.negative?)

    if header
      io.puts(aligned ? self.header : fields.join(separator))
      io.puts(header_line) if aligned
    end
    return if limit == 0

    if aggregate
      write_row(io, aggregate_values, aligned, separator)
    else
      written = 0
      walk_rows(visible: true) do |frame|
        write_row(io, frame.aggregate_values, aligned, separator)
        written += 1
        break if limit && written >= limit
      end
    end
  end

  def write_row(io, cells, aligned, separator)
    unless aligned
      io.puts(cells.join(separator))
      return
    end

    io.puts(cells.zip(fmts).map do |cell, pattern|
      cell.nil? ? format(text_format(pattern), '') : format(pattern, cell)
    end.join(' | '))
  end
end

# An expandable table with native Ruby and Polars storage backends.
# Collapse grouped rows to show their aggregates, or expand them to view the individual records.
#
# Copyright (c) 1999-2026 EcoFinSys LLC
class DataFrame
  include DataFrameModule

  def initialize(*args, separator: '|', **attributes)
    unless attributes.empty?
      raise ArgumentError, 'pass row fields as a hash or as keywords' unless args.empty?

      args << attributes
    end
    @collection = []
    @initialized = @row = @closed = false

    case args.size
    when 0 then nil
    when 1 then initialize_argument(args.first, separator)
    else assign(args)
    end
  end

  def self.load(filename, path: nil, types: nil, header: true, separator: '|', permitted_classes: [])
    file = path ? File.join(path, filename) : filename
    case File.extname(file)
    when '.txt'
      load_text(file, types, header, separator)
    when '.json'
      require 'oj'
      restore_structure(Oj.load_file(file, mode: :object, circular: true))
    when '.yaml', '.yml'
      require 'yaml'
      classes = [DataFrame, Date, DateTime, Time, Rational, Symbol] + dataframe_subclasses + permitted_classes
      restore_structure(YAML.safe_load_file(file, permitted_classes: classes, aliases: true))
    else
      raise ArgumentError, "unknown serializer for #{filename}"
    end
  end

  def self.load_text(file, types, header, separator)
    File.open(file, 'r:bom|utf-8') do |io|
      legacy = header && io.getc == '#'
      io.rewind
      csv = CSV.new(io, col_sep: separator, headers: header, strip: legacy)
      csv.map do |record|
        cells = header ? record.fields : record
        next cells unless types

        unless cells.size == types.size
          raise ArgumentError, "expected #{types.size} columns at record #{csv.lineno} in #{file}"
        end
        cells.each_with_index.map { |value, index| parse_cell(value, types[index]) }
      end
    end
  end

  def self.parse_cell(value, type)
    return value if value.nil? || type.nil? || type == String
    return nil if value.strip.empty?

    case type.name
    when 'Float'
      case value.strip
      when 'NaN' then Float::NAN
      when 'Infinity' then Float::INFINITY
      when '-Infinity' then -Float::INFINITY
      else Float(value)
      end
    when 'Integer'
      Integer(value, 10)
    when 'TrueClass', 'FalseClass'
      case value.strip.downcase
      when 'true', 'yes', 'y', '1' then true
      when 'false', 'no', 'n', '0' then false
      else raise ArgumentError, "invalid boolean #{value.inspect}"
      end
    when 'Date'
      value.include?('/') ? Date.strptime(value.strip, '%m/%d/%Y') : Date.iso8601(value.strip)
    when 'DateTime'
      DateTime.iso8601(value.strip)
    when 'Time'
      require 'time'
      Time.parse(value)
    else
      raise ArgumentError, "unsupported text column type #{type}"
    end
  end

  def self.dataframe_subclasses
    pending = DataFrame.subclasses
    classes = []
    until pending.empty?
      subclass = pending.pop
      classes << subclass
      pending.concat(subclass.subclasses)
    end
    classes
  end

  def self.restore_structure(frame)
    return frame unless frame.is_a?(DataFrame)

    # Check for cycles even when the object format preserves shared children.
    stack = [[frame, frame.each]]
    visiting = { frame => true }.compare_by_identity
    finished = {}.compare_by_identity
    until stack.empty?
      parent, children = stack.last
      child = begin
        children.next
      rescue StopIteration
        visiting.delete(parent)
        finished[parent] = true
        stack.pop
        next
      end
      parent.send(:validate_child, child)
      raise ArgumentError, 'saved dataframe contains a cycle' if visiting[child]

      parent.send(:register_parent, child)
      next if finished[child]

      visiting[child] = true
      stack << [child, child.each]
    end
    frame
  end

  private_class_method :load_text, :parse_cell, :dataframe_subclasses, :restore_structure

  private

  def initialize_argument(arg, separator)
    case arg
    when String
      loaded = self.class.load(arg, types: types, separator: separator)
      loaded.is_a?(Array) ? initialize_children(loaded) : copy_frame(loaded)
    when DataFrame
      copy_frame(arg)
    when Array
      if arg.empty? || arg.first.is_a?(Array) || arg.first.is_a?(Hash) ||
         arg.first.is_a?(OpenStruct) || arg.first.is_a?(DataFrame)
        initialize_children(arg)
      else
        assign(arg)
      end
    when Hash, OpenStruct
      values = arg.to_h.to_h { |field, value| [get_field(field), value] }
      assign(field_symbols.map { |symbol| values[symbol] })
    else
      raise ArgumentError, "cannot initialize #{self.class} from #{arg.class}"
    end
  end

  def initialize_children(children)
    children.each do |member|
      next if member.nil?

      child = case member
              when DataFrame then member
              when Array, Hash, OpenStruct then self.class.new(member)
              else raise ArgumentError, "invalid frame member #{member.inspect}"
              end
      validate_child(child)
      attach_child(child)
    end
    @initialized = true
  end

  def copy_frame(frame)
    validate_child(frame)
    frame.row? ? assign(frame.values) : initialize_children(frame.collection)
    @closed = frame.closed?
    @initialized = frame.initialized?
  end
end

module DataFramesModule
  include Enumerable

  def each(&block)
    @data.each(&block)
  end

  def [](index)
    @data[index]
  end

  def dump(...)
    @data.dump(...)
  end

  def header(...)
    @data.header(...)
  end

  def header_line(...)
    @data.header_line(...)
  end

  def size
    @data.size
  end

  def first(n = 1)
    @data.first(n)
  end
end
