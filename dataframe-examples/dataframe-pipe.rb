#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe-pipe.rb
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

# Pass the frame to a Ruby method with an extra argument.
# Adapted from pandas.
# https://pandas.pydata.org/docs/reference/api/pandas.DataFrame.pipe.html
require 'dataframe'

backend = ARGV.delete('--polars') ? :polars : :ruby

frame = DataFrame.from_columns(
  { city: %w[Boston Portland Boston Seattle], units: [2, 5, 2, 8], price: [4.0, nil, 4.0, 7.0] },
  backend: backend
)

def shipments_at_least(frame, minimum)
  units = DataFrame.col(:units)
  frame.filter(units >= minimum)
end

result = frame.pipe(method(:shipments_at_least), 5)
p result.col(:city)
