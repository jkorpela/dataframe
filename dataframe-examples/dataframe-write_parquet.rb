#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe-write_parquet.rb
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

# Write Parquet and check the round trip. Requires polars-df.
# Adapted from Ruby Polars.
# https://www.rubydoc.info/gems/polars-df/Polars/DataFrame#write_parquet-instance_method
require 'dataframe'
require 'tmpdir'

backend = ARGV.delete('--polars') ? :polars : :ruby

frame = DataFrame.from_columns(
  { city: %w[Boston Portland Boston Seattle], units: [2, 5, 2, 8], price: [4.0, nil, 4.0, 7.0] },
  backend: backend
)

Dir.mktmpdir('dataframe-parquet-') do |dir|
  path = File.join(dir, 'sales.parquet')
  frame.write_parquet(path)
  restored = DataFrame.read_parquet(path, backend: backend)
  p [File.size(path).positive?, frame.equals(restored)]
end
