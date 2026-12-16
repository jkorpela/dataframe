# frozen_string_literal: true

###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : dataframe.gemspec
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

require_relative 'lib/dataframe/version'

Gem::Specification.new do |spec|
  spec.name = 'dataframe'
  spec.version = DataFrame::VERSION
  spec.authors = ['Juha Korpela']
  spec.summary = 'Expandable dataframes with Ruby and Polars backends'
  spec.description = 'Expandable grouped tables, portable column expressions, and statistical operations.'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.3'
  spec.require_paths = ['lib']
  spec.files = Dir.glob('lib/**/*.rb') + %w[COPYRIGHT LICENSE README.rdoc dataframe.rb]
  spec.extra_rdoc_files = %w[COPYRIGHT LICENSE README.rdoc]
  spec.rdoc_options = ['--main', 'README.rdoc', '--title', 'DataFrame']

  spec.add_dependency 'csv', '~> 3.3'
  spec.add_dependency 'ostruct', '~> 0.6'
  spec.add_dependency 'oj', '~> 3.17'
end
