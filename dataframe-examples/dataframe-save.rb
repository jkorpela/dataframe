#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe-save.rb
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

# Save an expandable, named-schema frame as a YAML snapshot.
require 'dataframe'
require 'tmpdir'

backend = ARGV.delete('--polars') ? :polars : :ruby

class Shipments < DataFrame
  field :region, type: String, fmt: '%-6s'
  field :city, type: String, fmt: '%-9s'
  field :units, type: Integer, fmt: '%5d', aggregator: :sum
  field :price, type: Float, fmt: '%7.2f', aggregator: :avg
end

frame = Shipments.new([
  ['East', 'Boston', 2, 4.0],
  ['East', 'Portland', 3, nil],
  ['East', 'Boston', 2, 4.0],
  ['West', 'Portland', 5, 7.0],
  ['West', 'Seattle', 6, 9.0]
], backend: backend)

Dir.mktmpdir('dataframe-save-') do |dir|
  grouped = frame.by(:region, closed: true)
  grouped.save('shipments.yaml', path: dir)
  restored = Shipments.new(File.join(dir, 'shipments.yaml'), backend: backend)
  p [restored.first.closed?, restored.first.units]
end
