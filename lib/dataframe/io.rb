# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : io.rb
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

require 'json'

class DataFrame
  # Read and write data interchange formats at the leaf level.
  module TableIO
    module Readers
      # Read a CSV file or IO. The chosen backend handles parsing.
      def read_csv(source, backend: self.backend, separator: ',', has_header: true)
        if backend == :polars
          require 'polars'
          return from_table(Polars.read_csv(source, separator: separator, has_header: has_header),
                            backend: backend) if fields.empty?

          implementation = respond_to?(:native_schema, true) ? self : send(:polars_implementation)
          schema = implementation.send(:native_schema).compact
          unless has_header
            schema = fields.each_with_index.to_h { |name, index| ["column_#{index + 1}", schema[name]] }.compact
          end
          data = Polars.read_csv(source, separator: separator, has_header: has_header,
                                schema_overrides: schema, new_columns: has_header ? nil : fields)
          return from_table(data, backend: backend)
        end

        require 'csv'
        parsed = with_input(source) { |io| CSV.new(io, col_sep: separator).read }
        names = if has_header
                  parsed.shift || fields
                elsif fields.empty?
                  Array.new(parsed.first&.size || 0) { |index| "column_#{index + 1}" }
                else
                  fields
                end
        unless parsed.all? { |row| row.size == names.size }
          raise ArgumentError, 'CSV row width must match its header'
        end
        records = if parsed.empty?
                    []
                  else
                    names.zip(parsed.transpose).map do |name, cells|
                      type = infos[fields_by_name[name]]&.type
                      type ? cells.map { |cell| parse_cell(cell, type) } : infer_csv_column(cells)
                    end.transpose
                  end
        from_table(records, names: names, backend: backend)
      end

      # Read newline-delimited JSON objects from a file or IO.
      def read_ndjson(source, backend: self.backend)
        if backend == :polars
          require 'polars'
          return from_table(Polars.read_ndjson(source), backend: backend)
        end

        records = with_input(source) { |file| file.each_line.reject { |line| line.strip.empty? }.map { |line| JSON.parse(line) } }
        from_table(records, backend: backend)
      end

      # Decode Parquet using Polars and return a frame with the chosen backend.
      def read_parquet(source, backend: self.backend)
        require 'polars'
        from_table(Polars.read_parquet(source), backend: backend)
      end

      private

      def with_input(source)
        return yield(source) if source.respond_to?(:read)

        File.open(source, 'r') { |file| yield file }
      end

      def infer_csv_column(cells)
        values = cells.compact
        return cells if values.empty?
        return cells.map { |value| value == 'true' unless value.nil? } if values.all? { |value| %w[true false].include?(value) }
        if values.all? { |value| /\A[+-]?\d+\z/.match?(value) }
          return cells.map { |value| Integer(value, 10) unless value.nil? }
        end

        floats = cells.map { |value| Float(value, exception: false) unless value.nil? }
        floats.compact.size == values.size ? floats : cells
      end
    end

    # Write CSV to a path or IO. With no destination, return the CSV string.
    def write_csv(destination = nil, include_header: true, separator: ',', null_value: nil)
      if polars_backend?
        return polars_table.write_csv(destination, include_header: include_header, separator: separator,
                                     null_value: null_value)
      end

      output = CSV.generate(col_sep: separator) do |csv|
        csv << fields if include_header
        each_row { |record| csv << record.map { |cell| cell.nil? ? null_value : cell } }
      end
      write_table_text(destination, output)
    end
    alias to_csv write_csv

    # Write one JSON object per line to a path or IO, or return the text.
    def write_ndjson(destination = nil)
      return polars_table.write_ndjson(destination) if polars_backend?

      output = each_row(named: true).map do |record|
        serializable = record.transform_values { |value| value.is_a?(Float) && !value.finite? ? nil : value }
        JSON.generate(serializable) + "\n"
      end.join
      write_table_text(destination, output)
    end
    alias to_ndjson write_ndjson

    # Encode leaf rows as Parquet using Polars.
    def write_parquet(destination, **options)
      table = polars_backend? ? polars_table : to_polars
      table.write_parquet(destination, **options)
    end

    private

    def write_table_text(destination, text)
      return text unless destination

      if destination.respond_to?(:write)
        destination.write(text)
      else
        File.write(destination, text)
      end
      nil
    end
  end

  include TableIO
  extend TableIO::Readers
end
