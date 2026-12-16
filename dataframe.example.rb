#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe.example.rb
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

# Run the small demo with Ruby. Add --benchmark for the 100 GB comparison.
# --bytes sets the logical input size for a smaller or larger benchmark.
require 'json'
require 'optparse'
require 'rbconfig'

$LOAD_PATH.unshift(__dir__)
require 'dataframe'

module DataFrameBackendExample
  BACKENDS = %i[ruby polars].freeze
  DEFAULT_BYTES = 100_000_000_000
  PAYLOAD_WIDTH = 512 * 1024
  BATCH_BYTES = 128 * 1024 * 1024
  FIXED_BYTES = 6 * 8
  RECORD_BYTES = PAYLOAD_WIDTH + FIXED_BYTES
  HEX_ID_WIDTH = 16

  class Deliveries < DataFrame
    field :country, type: String, fmt: '%-12s'
    field :region, type: String, fmt: '%-11s'
    field :city, type: String, fmt: '%-10s'
    field :parcels, type: Integer, fmt: '%7d', aggregator: :sum
    field :hours, type: Float, fmt: '%7.2f', aggregator: :median
  end

  class BenchmarkFrame < DataFrame
    field :id, type: Integer
    field :country, type: Integer
    field :region, type: Integer
    field :city, type: Integer
    field :units, type: Integer, aggregator: :sum
    field :hours, type: Float, aggregator: :avg
    field :payload, type: String, aggregator: :count
  end

  SHIPMENTS = [
    ['Canada', 'Ontario', 'Ottawa', 10, 3.0],
    ['Canada', 'Ontario', 'Toronto', 15, 5.0],
    ['USA', 'Maine', 'Portland', 8, nil],
    ['USA', 'Oregon', 'Portland', 20, 2.0],
    ['USA', 'Oregon', 'Portland', 11, 4.0]
  ].freeze

  def self.demo
    BACKENDS.each do |backend|
      df = backend == :ruby ? Deliveries.new(SHIPMENTS) : Deliveries.new(SHIPMENTS, backend: :polars)
      grouped = df.by(:country, :region, :city, closed: true)
      grouped.find { |country| country.country == 'USA' }.open
      puts
      puts "#{df.backend} delivery summaries with USA open"
      print grouped.to_s(header: true)
      puts "#{grouped.sum(:parcels)} parcels across #{grouped.count} shipments."
    end
  end

  def self.available_memory
    available = File.foreach('/proc/meminfo').find { |line| line.start_with?('MemAvailable:') }.split[1].to_i * 1024
    group = File.foreach('/proc/self/cgroup').find { |line| line.start_with?('0::') }
    return available unless group

    path = File.join('/sys/fs/cgroup', group.delete_prefix('0::').strip)
    while path.start_with?('/sys/fs/cgroup/')
      max_file = File.join(path, 'memory.max')
      if File.file?(max_file)
        limit = File.read(max_file).strip
        if limit != 'max'
          used = File.read(File.join(path, 'memory.current')).to_i
          available = [available, limit.to_i - used].min
        end
      end
      path = File.dirname(path)
    end
    available
  end

  def self.make_dataset(bytes, backend)
    row_count = [bytes / RECORD_BYTES, 1].max
    rows_per_batch = BATCH_BYTES / RECORD_BYTES
    root = BenchmarkFrame.new(backend: backend)
    built_bytes = 0

    (0...row_count).each_slice(rows_per_batch) do |indices|
      records = indices.map do |index|
        width = index == row_count - 1 ? bytes - index * RECORD_BYTES - FIXED_BYTES : PAYLOAD_WIDTH
        payload = 'x' * width
        payload[0, HEX_ID_WIDTH] = index.to_s(16).rjust(HEX_ID_WIDTH, '0')
        built_bytes += FIXED_BYTES + payload.bytesize
        bucket = index * 64 / row_count
        [index, bucket / 16, bucket / 4 % 4, bucket % 4, index % 97, index.fdiv(row_count), payload.freeze]
      end
      root.append(BenchmarkFrame.new(records, backend: backend))
    end
    raise "constructed #{built_bytes} bytes, expected #{bytes}" unless built_bytes == bytes

    [root, row_count]
  end

  def self.measure(timings, label)
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    timings[label] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    warn format('  %-35s %9.3f s', label, timings.fetch(label))
    result
  end

  def self.benchmark_worker(bytes, backend)
    warn "Running #{backend} with #{bytes} logical bytes"
    timings = {}
    df, expected_count = measure(timings, 'Build dataframe') { make_dataset(bytes, backend) }
    actual_count = measure(timings, 'Count rows') { df.count }
    raise 'row count mismatch' unless expected_count == actual_count

    sum = measure(timings, 'Sum units') { df.sum(:units) }
    average = measure(timings, 'Average hours') { df.avg(:hours) }
    grouped = measure(timings, 'Group by country, region, city') { df.by(:country, :region, :city, closed: true) }
    measure(timings, 'Render collapsed groups') { grouped.to_s(aligned: false) }
    grand_total = measure(timings, 'Calculate grand total') { grouped.aggregate_values }
    measure(timings, 'Render collapsed groups 100 times') do
      100.times { grouped.to_s(aligned: false) }
    end
    updated = measure(timings, 'Edit a cell and refresh total') do
      df.each_leaf.first.set_field(:units, 1)
      grouped.aggregate_values
    end
    unless grand_total[4] == sum && grand_total[6] == expected_count && updated[4] == sum + 1
      raise 'grouped totals did not match the underlying rows'
    end

    peak_kib = File.foreach('/proc/self/status').find { |line| line.start_with?('VmHWM:') }.split[1].to_i
    puts JSON.generate(rows: actual_count, sum: sum, average: average, peak_kib: peak_kib, timings: timings)
  end

  def self.benchmark(bytes)
    required = bytes * 13 / 10 + 100_000_000
    available = available_memory
    if available < required
      abort "Benchmark size #{bytes} bytes requires about #{required} available bytes. Detected #{available}. Use --bytes to select a smaller size."
    end

    results = BACKENDS.to_h do |backend|
      command = [RbConfig.ruby, File.expand_path(__FILE__), '--worker', backend.to_s, '--bytes', bytes.to_s]
      output = IO.popen(command, &:read)
      abort "#{backend} benchmark exited with #{$?.exitstatus || $?.termsig}" unless $?.success?

      [backend, JSON.parse(output)]
    end
    ruby, polars = results.values_at(:ruby, :polars)
    unless ruby.values_at('rows', 'sum') == polars.values_at('rows', 'sum') &&
           (ruby.fetch('average') - polars.fetch('average')).abs < 1e-12
      raise 'the backends produced different totals'
    end

    puts
    puts "Compared #{ruby.fetch('rows')} rows and #{bytes} logical, uncompressed bytes per backend."
    puts 'Logical bytes count six eight-byte scalars per row and the bytes in its stored payload.'
    puts
    puts format('%-37s %12s %12s', 'Operation', 'Ruby', 'Polars')
    ruby.fetch('timings').each do |label, time|
      puts format('%-37s %10.3f s %10.3f s', label, time, polars.fetch('timings').fetch(label))
    end
    puts format('%-37s %8.2f GiB %8.2f GiB', 'Peak resident memory',
                ruby.fetch('peak_kib').fdiv(2**20), polars.fetch('peak_kib').fdiv(2**20))
  end

  def self.run(arguments)
    options = { bytes: DEFAULT_BYTES, benchmark: false }
    parser = OptionParser.new do |command|
      command.banner = "Usage: ruby #{File.basename(__FILE__)} [--benchmark [--bytes N]]"
      command.on('--benchmark', 'Run the size comparison, default 100 GB') { options[:benchmark] = true }
      command.on('--bytes N', Integer, 'Logical bytes per backend') { |bytes| options[:bytes] = bytes }
      command.on('--worker BACKEND', BACKENDS.map(&:to_s)) { |backend| options[:worker] = backend.to_sym }
    end
    parser.parse!(arguments)
    abort parser.to_s unless arguments.empty?
    abort 'Size must hold at least one row.' if options[:bytes] < FIXED_BYTES + HEX_ID_WIDTH

    if options[:worker]
      benchmark_worker(options[:bytes], options[:worker])
    elsif options[:benchmark]
      benchmark(options[:bytes])
    else
      demo
    end
  end
end

DataFrameBackendExample.run(ARGV) if $PROGRAM_NAME == __FILE__
