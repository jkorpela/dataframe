#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe-from_table.rb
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

# Build one frame from hashes and another from positional records.
# Adapted from Ruby Polars.
# https://www.rubydoc.info/gems/polars-df/Polars/DataFrame#initialize-instance_method
require 'dataframe'

backend = ARGV.delete('--polars') ? :polars : :ruby

observations = [{ station: 'SEA', rain: 14 }, { station: 'PDX', rain: 9 }]
named = DataFrame.from_table(observations, backend: backend)
positional = DataFrame.from_table(
  [['SEA', 14], ['PDX', 9]], names: %i[station rain], backend: backend
)
p named.equals(positional)
