#!/usr/bin/env ruby
# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe-explode.rb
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

# Expand one list cell into multiple rows and keep its shipment ID.
# Adapted from pandas.
# https://pandas.pydata.org/docs/reference/api/pandas.DataFrame.explode.html
require 'dataframe'

backend = ARGV.delete('--polars') ? :polars : :ruby

shipments = DataFrame.from_columns(
  { shipment: [101, 102], items: [%w[tea cocoa], %w[coffee]] }, backend: backend
)
puts shipments.explode(:items).to_s(header: true)
