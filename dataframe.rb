# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe.rb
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

# Define a single schema by subclassing DataFrame.
# Sales.new(rows) uses Ruby. Sales.new(rows, backend: :polars) uses Polars.
# Descendants of a frame inherit its backend. To convert a whole tree, pass
# the source frame to the constructor with the desired backend.
require_relative 'lib/dataframe/version'
require_relative 'lib/dataframe/core'

module DataFrameBackends
  OBJECT_FORMATS = %w[.json .yaml .yml].freeze
  CLASS_LOCK = Mutex.new
  private_constant :OBJECT_FORMATS, :CLASS_LOCK

  module Constructor
    def backend
      :ruby
    end

    def new(*args, backend: self.backend, **options, &block)
      return super(*args, **options, &block) if backend == self.backend

      implementation = case backend
                       when :ruby then schema_class
                       when :polars then polars_implementation
                       else raise ArgumentError, "unknown dataframe backend #{backend.inspect}"
                       end
      raise ArgumentError, 'declare a schema as a subclass of DataFrame' if implementation == self

      implementation.new(*args, **options, &block)
    end

    def load(filename, path: nil, **options)
      return super unless File.extname(filename) == '.parquet'

      require 'polars'
      Polars.read_parquet(path ? File.join(path, filename) : filename)
    end

    private

    def schema_class
      @dataframe_schema_class || self
    end

    def polars_implementation
      require_relative 'lib/dataframe/polars'
      CLASS_LOCK.synchronize do
        @polars_implementation ||= Class.new(self).tap do |implementation|
          implementation.instance_variable_set(:@dataframe_schema_class, self)
          implementation.include(PolarsDataFrameStorage)
          implementation.include(PolarsObjectFiles)
          implementation.extend(PolarsObjectFiles::Reader)
        end
      end
    end
  end

  module PolarsObjectFiles
    module Reader
      def load(filename, **options)
        return super unless OBJECT_FORMATS.include?(File.extname(filename))

        schema_class.load(filename, **options)
      end
    end

    def save(filename, **options)
      return super unless OBJECT_FORMATS.include?(File.extname(filename))

      self.class.new(self, backend: :ruby).save(filename, **options)
    end
  end

  module Frame
    def backend
      self.class.backend
    end

    def to_polars
      implementation = self.class.send(:polars_implementation)
      data = row? ? [values] : rows
      implementation.send(:table_from_rows, data, typed: !row?)
    end

    def save(filename, path: nil, **options)
      return super unless File.extname(filename) == '.parquet'

      file = path ? File.join(path, filename) : filename
      to_polars.write_parquet(file)
    end

    private

    def initialize_argument(arg, separator)
      native_table?(arg) ? copy_frame(arg) : super
    end

    def copy_frame(frame)
      if native_table?(frame)
        unless frame.columns.sort == fields.sort
          raise ArgumentError, "expected Polars columns #{fields.inspect}, got #{frame.columns.inspect}"
        end

        return initialize_children(frame.select(fields).rows)
      end

      if frame.is_a?(DataFrame) && frame.backend != backend
        raise ArgumentError, 'expected a dataframe with the same schema' unless frame.infos == infos

        frame = convert_tree(frame)
      end
      super(frame)
    end

    def convert_tree(source)
      pending = [[source, false]]
      converted = {}.compare_by_identity
      until pending.empty?
        node, expanded = pending.pop
        next if converted.key?(node)

        if node.row?
          converted[node] = new_row(node.values)
        elsif expanded
          converted[node] = if node.initialized?
                              self.class.new(node.map { |child| converted.fetch(child) })
                            else
                              self.class.new
                            end
        else
          pending << [node, true]
          node.collection.reverse_each { |child| pending << [child, false] }
          next
        end
        converted.fetch(node).close if node.closed?
      end
      converted.fetch(source)
    end

    def validate_child(child)
      super
      return if child.backend == backend

      raise ArgumentError, "convert the child to the #{backend} backend before attaching it"
    end

    def summarize(symbol, info)
      if defined?(Polars::Expr) && info.aggregator.is_a?(Polars::Expr)
        selected = to_polars.select(info.aggregator)
        raise ArgumentError, 'a summary expression must return one row' unless selected.height == 1

        return selected.row(0).first
      end

      super
    end

    def native_table?(value)
      defined?(Polars::DataFrame) && value.is_a?(Polars::DataFrame)
    end
  end
end

DataFrame.singleton_class.prepend(DataFrameBackends::Constructor)
DataFrame.prepend(DataFrameBackends::Frame)

require_relative 'lib/dataframe/operations'
require_relative 'lib/dataframe/statistics'
require_relative 'lib/dataframe/relations'
require_relative 'lib/dataframe/io'
