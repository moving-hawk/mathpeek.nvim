-- O(1) doubly-linked list LRU cache for rendered PNG frames.
local M = {}

M.DEFAULT_CAPACITY = 64

local function link_front(head, node)
  local first = head.next
  node.prev = head
  node.next = first
  first.prev = node
  head.next = node
end

local function unlink(node)
  local p = node.prev
  local n = node.next
  if p then
    p.next = n
  end
  if n then
    n.prev = p
  end
  node.prev = nil
  node.next = nil
end

--- Create a new independent O(1) LRU cache instance.
---@param capacity number|nil
---@return table lru
function M.new(capacity)
  local cap = tonumber(capacity)
  if cap == nil then
    cap = M.DEFAULT_CAPACITY
  else
    cap = math.max(0, math.floor(cap))
  end

  local head = {}
  local tail = {}
  head.next = tail
  tail.prev = head

  local nodes = {}
  local count = 0
  local hits = 0
  local misses = 0

  local instance = {}

  local function evict_one()
    local lru = tail.prev
    if not lru or lru == head then
      return false
    end
    unlink(lru)
    nodes[lru.key] = nil
    count = count - 1
    return true
  end

  function instance:get(key)
    if cap <= 0 or key == nil then
      misses = misses + 1
      return nil
    end
    local node = nodes[key]
    if not node then
      misses = misses + 1
      return nil
    end
    unlink(node)
    link_front(head, node)
    hits = hits + 1
    return node.value
  end

  function instance:peek(key)
    local node = key ~= nil and nodes[key] or nil
    return node and node.value or nil
  end

  function instance:put(key, value)
    if cap <= 0 or key == nil or value == nil then
      return
    end
    local existing = nodes[key]
    if existing then
      existing.value = value
      unlink(existing)
      link_front(head, existing)
      return
    end

    while count >= cap do
      if not evict_one() then
        break
      end
    end

    local node = { key = key, value = value }
    nodes[key] = node
    link_front(head, node)
    count = count + 1
  end

  function instance:delete(key)
    local node = key ~= nil and nodes[key] or nil
    if not node then
      return false
    end
    unlink(node)
    nodes[key] = nil
    count = count - 1
    return true
  end

  function instance:clear()
    head.next = tail
    tail.prev = head
    nodes = {}
    count = 0
  end

  function instance:set_capacity(new_cap)
    local parsed = tonumber(new_cap)
    if parsed == nil then
      cap = M.DEFAULT_CAPACITY
    else
      cap = math.max(0, math.floor(parsed))
    end
    if cap == 0 then
      instance:clear()
      return
    end
    while count > cap do
      if not evict_one() then
        break
      end
    end
  end

  function instance:size()
    return count
  end

  function instance:capacity()
    return cap
  end

  function instance:stats()
    return {
      size = count,
      capacity = cap,
      hits = hits,
      misses = misses,
    }
  end

  function instance:keys()
    local out = {}
    local cur = head.next
    while cur and cur ~= tail do
      out[#out + 1] = cur.key
      cur = cur.next
    end
    return out
  end

  return instance
end

local default_cache = M.new(M.DEFAULT_CAPACITY)

local function encode_field(val)
  local s = tostring(val or '')
  return tostring(#s) .. ':' .. s
end

--- Build a collision-free SHA-256 cache key from render parameters.
--- Includes lang, display, injected source, preamble, root, fg, px_per_pt, cell_px, max_px.
---@param params table
---@return string key
function M.make_key(params)
  params = params or {}
  local style = type(params.style) == 'table' and params.style or {}
  local fg = params.fg or style.fg or ''
  local px_per_pt = tonumber(params.px_per_pt or style.px_per_pt) or 0
  local cell_px = params.cell_px or style.cell_px or {}
  local cell_w = tonumber(cell_px[1]) or 0
  local cell_h = tonumber(cell_px[2]) or 0
  local max_px = params.max_px or style.max_px or {}
  local max_w = tonumber(max_px[1]) or 0
  local max_h = tonumber(max_px[2]) or 0

  local raw = table.concat({
    encode_field(params.lang or ''),
    encode_field(params.display and '1' or '0'),
    encode_field(params.source or ''),
    encode_field(params.preamble or ''),
    encode_field(params.root or ''),
    encode_field(fg),
    encode_field(string.format('%.6f', px_per_pt)),
    encode_field(string.format('%dx%d', math.floor(cell_w), math.floor(cell_h))),
    encode_field(string.format('%dx%d', math.floor(max_w), math.floor(max_h))),
  }, '|')

  if vim and vim.fn and type(vim.fn.sha256) == 'function' then
    return vim.fn.sha256(raw)
  end
  return raw
end

--- Configure the shared LRU cache (e.g., cache_size).
---@param opts table|nil { cache_size?: number, max_size?: number }
function M.configure(opts)
  opts = opts or {}
  local cap = opts.cache_size
  if cap == nil then
    cap = opts.max_size
  end
  if cap ~= nil then
    default_cache:set_capacity(cap)
  else
    default_cache:set_capacity(M.DEFAULT_CAPACITY)
  end
end

function M.get(key)
  return default_cache:get(key)
end

function M.peek(key)
  return default_cache:peek(key)
end

function M.put(key, value)
  default_cache:put(key, value)
end

function M.delete(key)
  return default_cache:delete(key)
end

function M.clear()
  default_cache:clear()
end

function M.size()
  return default_cache:size()
end

function M.capacity()
  return default_cache:capacity()
end

function M.stats()
  return default_cache:stats()
end

function M._reset(capacity)
  default_cache = M.new(capacity)
end

return M
