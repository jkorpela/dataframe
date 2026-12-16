# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe.test.rb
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

require 'minitest/autorun'
require 'tmpdir'

$LOAD_PATH.unshift(__dir__)
require 'dataframe'

class CombinedSales < DataFrame
  field :country, type: String
  field :region, type: String
  field :city, type: String
  field :units, type: Integer, aggregator: :sum
  field :hours, type: Float, aggregator: :median
  field :channel, type: String, aggregator: :distinct_count

  def metric
    [units, hours, channel]
  end
end

class CombinedDataFrameTest < Minitest::Test
  BACKENDS = %i[ruby polars].freeze

  def entries
    [
      ['Canada', 'Ontario', 'Toronto', 5, 10.0, 'Web'],
      ['Canada', 'Ontario', 'Toronto', 3, 20.0, 'Shop'],
      ['Canada', 'Ontario', 'Ottawa', 6, 90.0, 'Shop'],
      ['Canada', 'Quebec', 'Montreal', 4, nil, nil],
      ['USA', 'Maine', 'Portland', 7, 3.0, 'Web'],
      ['USA', 'Oregon', 'Portland', 2, 27.0, 'Web']
    ]
  end

  def test_the_same_schema_selects_either_backend
    ruby = CombinedSales.new(entries)
    explicit_ruby = CombinedSales.new(entries, backend: :ruby)
    polars = CombinedSales.new(entries, backend: :polars)
    assert_equal :ruby, ruby.backend
    assert_equal :ruby, explicit_ruby.backend
    assert_equal :polars, polars.backend
    assert_kind_of CombinedSales, polars
    assert_equal ruby.rows, polars.rows
    assert_equal [27, 20.0, 2], polars.metric
    assert_equal ruby.metric, polars.metric
    assert_equal :polars, polars.class.new.backend
    assert_equal :ruby, polars.class.new(backend: :ruby).backend
    assert_equal :polars, CombinedSales.new(country: 'USA', units: 4, backend: :polars).backend
    assert_raises(ArgumentError) { CombinedSales.new(entries, backend: :unknown) }
  end

  def test_all_reducers_are_available_on_both_backends
    frame_class = Class.new(DataFrame) { field :number, type: Integer }
    BACKENDS.each do |backend|
      frame = frame_class.new([[-12], [-3], [nil], [-6]], backend: backend)
      assert_equal [-21, 189, -12, -3, 3, -7.0, -6.0, 3],
                   %i[sum sumsq min max count avg median distinct_count].map { |name| frame.public_send(name, :number) }
      assert_in_delta 14.0, frame.var(:number)
      assert_in_delta Math.sqrt(14), frame.std(:number)
      assert_equal 4, frame.count
      assert_nil frame_class.new(backend: backend).median(:number)
    end
  end

  def test_nested_groups_keep_their_backend_and_visibility
    rendered = BACKENDS.map do |backend|
      frame = CombinedSales.new(entries, backend: backend)
      countries = frame.by(:country, :region, :city, closed: true)
      canada = countries.first
      ontario = canada.first
      toronto = ontario.last
      assert_equal [backend] * 4, [countries, canada, ontario, toronto].map(&:backend)
      assert toronto.closed?
      assert_equal [8, 15.0, 2], toronto.metric
      assert_equal [18, 9], countries.visible_rows.map { |row| row[3] }

      canada.open
      ontario.open
      toronto.open
      assert_equal [6, 5, 3, 4, 9], countries.visible_rows.map { |row| row[3] }
      assert_equal [27, 20.0, 2], countries.aggregate.metric
      assert_equal backend, countries.aggregate.backend
      assert_equal backend, countries.subgroup(:channel).backend
      assert_equal backend, frame.first(2).backend
      assert_equal backend, frame.select { |row| row.units > 4 }.backend
      assert_equal backend, frame.dup.backend
      countries.to_s(header: true)
    end
    assert_equal rendered.first, rendered.last
  end

  def test_shared_changes_refresh_summaries_on_both_backends
    BACKENDS.each do |backend|
      flat = CombinedSales.new(entries, backend: backend)
      tree = flat.by(:country, :region, :city, closed: true)
      assert_equal 27, tree.units
      flat.first.set_field(:units, 15)
      assert_equal 37, tree.units

      additional = CombinedSales.new('USA', 'Maine', 'Portland', 10, 12.0, 'Web', backend: backend)
      tree.last.append(additional)
      assert_equal 47, tree.units
      assert_equal 37, flat.units
      assert_raises(ArgumentError) { tree.last.append(tree) }
    end
  end

  def test_conversion_preserves_open_state_and_shared_rows
    BACKENDS.each do |backend|
      other = backend == :ruby ? :polars : :ruby
      leaf = CombinedSales.new(entries.first, backend: backend)
      child = CombinedSales.new([leaf], backend: backend).close
      source = CombinedSales.new([child, leaf], backend: backend)
      converted = CombinedSales.new(source, backend: other)

      assert_equal other, converted.backend
      assert_equal other, converted.first.first.backend
      assert converted.first.closed?
      assert_same converted.first.first, converted.last
      assert_equal source.visible_rows, converted.visible_rows

      converted.last.set_field(:units, 7)
      assert_equal 14, converted.units
      assert_equal 10, source.units
      assert_raises(ArgumentError) { converted.append(leaf) }
      assert_raises(ArgumentError) { source.append(converted.last) }
    end
  end

  def test_native_polars_import_and_export_for_either_backend
    native = CombinedSales.new(entries).to_polars
    assert_instance_of Polars::DataFrame, native
    selected = native.filter(Polars.col('units') >= 5)
    BACKENDS.each do |backend|
      imported = CombinedSales.new(selected.select(selected.columns.reverse), backend: backend)
      assert_equal backend, imported.backend
      assert_equal [5, 6, 7], imported.col(:units)
      assert_equal selected.rows, imported.to_polars.rows
      assert_raises(ArgumentError) { CombinedSales.new(selected.select('units'), backend: backend) }
    end
  end

  def test_the_same_file_formats_work_on_both_backends
    Dir.mktmpdir do |dir|
      BACKENDS.each do |writer_backend|
        leaf = CombinedSales.new(entries.first, backend: writer_backend)
        tree = CombinedSales.new([CombinedSales.new([leaf], backend: writer_backend).close, leaf],
                                 backend: writer_backend)
        %w[txt parquet json yaml].each do |ext|
          path = File.join(dir, "sales.#{ext}")
          tree.save(path)
          BACKENDS.each do |reader_backend|
            loaded = CombinedSales.new(path, backend: reader_backend)
            assert_equal reader_backend, loaded.backend
            assert_equal tree.rows, loaded.rows
            next unless %w[json yaml].include?(ext)

            assert loaded.first.closed?
            assert_same loaded.first.first, loaded.last
          end
        end
      end
    end
  end

  def test_ruby_custom_aggregators_and_explicit_polars_expressions
    CombinedSales.new(entries, backend: :polars)
    schema = Class.new(DataFrame) do
      field :total, type: Integer, aggregator: ->(cells) { cells.compact.sum * 2 }
      field :width, type: Integer, aggregator: (Polars.col('width').max - Polars.col('width').min)
    end
    BACKENDS.each do |backend|
      frame = schema.new([[1, 4], [2, 9]], backend: backend)
      assert_equal [6, 5], frame.aggregate_values
    end
  end
end
