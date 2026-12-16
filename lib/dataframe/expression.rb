# frozen_string_literal: true

#--
###############################################################################
#
# Copyright (c) 1999-2026 EcoFinSys LLC
#
# File    : expression.rb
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
#++

class DataFrame
  # A column expression evaluated by either Ruby or Polars. Build one with
  # DataFrame.col, then use it in filter, select, or with_columns.
  class Expression
    attr_reader :name

    def initialize(node, name: nil)
      @node = node
      @name = name
      freeze
    end

    # Give the output column a name.
    def as(name)
      self.class.new(@node, name: name.to_s)
    end
    alias_method :alias, :as

    # Return an expression for membership in a sequence of values.
    def is_in(values)
      expression(:is_in, values.to_a.dup.freeze)
    end

    # Return an expression that detects nil cells.
    def is_null
      expression(:is_null)
    end

    # Return an expression that detects cells with a value.
    def is_not_null
      expression(:is_not_null)
    end

    %i[+ - * / % ** == != < <= > >= & |].each do |operator|
      define_method(operator) { |other| expression(operator, other) }
    end

    def ~
      expression(:not)
    end

    # Support scalar-first arithmetic, such as 100 * DataFrame.col(:rate).
    def coerce(value)
      [self.class.new([:literal, value]), self]
    end

    def evaluate(record) # :nodoc:
      operation, left, right = @node
      return record.fetch(left) if operation == :column
      return left if operation == :literal

      value = left.evaluate(record)
      operand = right.is_a?(Expression) ? right.evaluate(record) : right
      case operation
      when :is_null then value.nil?
      when :is_not_null then !value.nil?
      when :is_in then operand.include?(value) unless value.nil?
      when :not then !value unless value.nil?
      when :& then false == value || false == operand ? false : (value && operand)
      when :| then true == value || true == operand ? true : (value.nil? || operand.nil? ? nil : false)
      when :==, :!=
        if !right.is_a?(Expression) && right.nil?
          operation == :== ? value.nil? : !value.nil?
        else
          value.public_send(operation, operand) unless value.nil? || operand.nil?
        end
      else
        return nil if value.nil? || operand.nil?

        operation == :/ ? value.fdiv(operand) : value.public_send(operation, operand)
      end
    end

    def to_polars # :nodoc:
      operation, left, right = @node
      case operation
      when :column then Polars.col(left)
      when :literal then Polars.lit(left)
      when :is_null, :is_not_null then left.to_polars.public_send(operation)
      when :not then left.to_polars.not_
      when :is_in then left.to_polars.is_in(right)
      else
        value = left.to_polars
        return value.is_null if operation == :== && right.nil?
        return value.is_not_null if operation == :!= && right.nil?

        operand = right.is_a?(Expression) ? right.to_polars : Polars.lit(right)
        value.public_send(operation, operand)
      end
    end

    private

    def expression(operation, operand = nil)
      self.class.new([operation, self, operand], name: name)
    end
  end
end
