require "set"
require_relative "../lib/harness/loader"

class Tag
  def initialize(code)
    @code = code
  end
end

class Entry
  def initialize(name, kind)
    @name = name
    @kind = kind
  end
end

Record = Struct.new(:id, :name, :tag, :enabled)

SYMBOLS = %i[alpha beta gamma delta epsilon zeta eta].freeze
CODES = %i[c0 c1 c2 c3 c4].freeze
KINDS = %i[k0 k1 k2].freeze

NUM_NODE_CLASSES = 30
LEAF_TYPES = 8

NODE_SPECS = []
NODE_CLASSES = NUM_NODE_CLASSES.times.map do |c|
  r = Random.new(c)
  nfields = 3 + r.rand(3)
  kinds = nfields.times.map do
    if c >= NUM_NODE_CLASSES - 8
      [:leaf, r.rand(LEAF_TYPES)]
    else
      case r.rand(10)
      when 0..3 then [:leaf, r.rand(LEAF_TYPES)]
      when 4..5 then [:node, c + 1 + r.rand(NUM_NODE_CLASSES - c - 1)]
      when 6..7 then [:ary, c + 1 + r.rand(NUM_NODE_CLASSES - c - 1)]
      when 8 then [:hash, c + 1 + r.rand(NUM_NODE_CLASSES - c - 1)]
      else [:entry]
      end
    end
  end
  NODE_SPECS << kinds
  Struct.new(*nfields.times.map { |f| :"f#{f}" })
end

def build_leaf(kind, i)
  case kind
  when 0 then "s#{i}"
  when 1 then SYMBOLS[i % SYMBOLS.size]
  when 2 then i
  when 3 then i * 1.5
  when 4 then true
  when 5 then false
  when 6 then nil
  else Time.at(i)
  end
end

def build_node(c, depth, i)
  NODE_CLASSES[c].new(*NODE_SPECS[c].map.with_index do |(kind, arg), f|
    j = i * 31 + f
    case kind
    when :leaf then build_leaf(arg, j)
    when :node then depth < 4 ? build_node(arg, depth + 1, j) : nil
    when :ary then depth < 4 ? Array.new(2) { |k| build_node(arg, depth + 1, j + k) } : []
    when :hash then depth < 4 ? { a: build_node(arg, depth + 1, j), b: build_node(arg, depth + 1, j + 1) } : {}
    when :entry then Entry.new("e#{j}", KINDS[j % KINDS.size])
    end
  end)
end

def build_tree(seed = 0)
  root = Array.new(150) { |k| Record.new(k, "r#{k}", Tag.new(CODES[k % CODES.size]), k.odd?) }
  r = Random.new(seed)
  3.times { |k| root.insert(r.rand(root.size), build_node(k, 0, seed + k)) }
  root << Set.new([:alpha, :beta, 1, 2.5, "x", nil])
  root
end

# Recursively freeze a heterogeneous object graph via case/when class dispatch.
# Intentionally checks `case obj` without a leading `obj.frozen?` guard so
# immediate leaves (Integer, Float, Symbol, true, false, nil — which are always
# frozen in Ruby) and repeated walks still exercise the full class dispatch.
def deep_freeze(obj)
  case obj
  when Hash
    obj.each_value { |v| deep_freeze(v) }
  when Array, Set
    obj.each { |v| deep_freeze(v) }
  when Struct
    obj.each_pair { |_k, v| deep_freeze(v) }
  when String, Symbol, Integer, Float, TrueClass, FalseClass, NilClass, Time
    # leaves
  else
    obj.instance_variables.each { |ivar| deep_freeze(obj.instance_variable_get(ivar)) }
  end
  obj.freeze
end

TREE = build_tree

run_benchmark(10) do
  i = 0
  while i < 3000
    deep_freeze(TREE)
    i += 1
  end
end

# Correctness check outside the hot path
def assert_deep_frozen(obj)
  raise "expected frozen: #{obj.inspect}" unless obj.frozen?
  case obj
  when Hash
    obj.each_value { |v| assert_deep_frozen(v) }
  when Array, Set
    obj.each { |v| assert_deep_frozen(v) }
  when Struct
    obj.each_pair { |_k, v| assert_deep_frozen(v) }
  when String, Symbol, Integer, Float, TrueClass, FalseClass, NilClass, Time
    # leaves
  else
    obj.instance_variables.each { |ivar| assert_deep_frozen(obj.instance_variable_get(ivar)) }
  end
end

assert_deep_frozen(TREE)
