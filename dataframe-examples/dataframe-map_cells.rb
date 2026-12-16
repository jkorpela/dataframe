#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe-map_cells.rb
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

# Apply a Ruby block to cells and declare the result types.
# Adapted from pandas.
# https://pandas.pydata.org/docs/reference/api/pandas.DataFrame.map.html
require 'dataframe'

backend = ARGV.delete('--polars') ? :polars : :ruby

frame = DataFrame.from_columns(
  { city: %w[Boston Portland Boston Seattle], units: [2, 5, 2, 8], price: [4.0, nil, 4.0, 7.0] },
  backend: backend
)

mapped = frame.map_cells(return_types: { city: String, units: Integer, price: Float }) do |cell|
  cell.is_a?(String) ? cell.upcase : cell
end
puts mapped.to_s(header: true)
