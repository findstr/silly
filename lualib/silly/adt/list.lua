---@class silly.adt.list
---@field count integer
---@field head any
---@field tail any
---@field prev table<any, any>
---@field next table<any, any>
---@field present table<any, boolean>
local M = {}
local mt = { __index = M }

local pairs = pairs
local rawequal = rawequal

function M.new()
	---@type silly.adt.list
	local list = {
		count = 0,
		head = nil,
		tail = nil,
		prev = {},
		next = {},
		present = {},
	}
	setmetatable(list, mt)
	return list
end

---@param self silly.adt.list
---@param v any
function M:pushback(v)
	if v == nil then
		error("value cannot be nil", 2)
	end
	local present = self.present
	if present[v] then
		error("value duplicated")
	end
	local tail = self.tail
	if tail == nil then
		self.head, self.tail = v, v
	else
		self.prev[v] = tail
		self.next[tail] = v
		self.tail = v
	end
	present[v] = true
	self.count = self.count + 1
end

---@param self silly.adt.list
---@param v any
function M:pushfront(v)
	if v == nil then
		error("value cannot be nil", 2)
	end
	local present = self.present
	if present[v] then
		error("value duplicated")
	end
	local head = self.head
	if head == nil then
		self.head, self.tail = v, v
	else
		self.next[v] = head
		self.prev[head] = v
		self.head = v
	end
	present[v] = true
	self.count = self.count + 1
end

-- Join the neighbors of v. The caller updates the links of v.
---@param self silly.adt.list
---@param v any
local function unlink(self, v)
	local prev, next = self.prev, self.next
	local p, n = prev[v], next[v]
	if p == nil then
		self.head = n
	else
		next[p] = n
	end
	if n == nil then
		self.tail = p
	else
		prev[n] = p
	end
	return prev, next
end

---@param self silly.adt.list
---@param v any
---@return nil, string? err
function M:moveback(v)
	if not self.present[v] then
		return nil, "Removed"
	end
	local tail = self.tail
	if rawequal(tail, v) then
		return
	end
	local prev, next = unlink(self, v)
	next[tail] = v
	prev[v] = tail
	next[v] = nil
	self.tail = v
end

---@param self silly.adt.list
---@param v any
---@return nil, string? err
function M:movefront(v)
	if not self.present[v] then
		return nil, "Removed"
	end
	local head = self.head
	if rawequal(head, v) then
		return
	end
	local prev, next = unlink(self, v)
	prev[head] = v
	next[v] = head
	prev[v] = nil
	self.head = v
end

---@param self silly.adt.list
---@param v any
---@return nil, string? err
local function remove(self, v)
	local present = self.present
	if not present[v] then
		return nil, "Removed"
	end
	local prev, next = unlink(self, v)
	prev[v], next[v] = nil, nil
	self.count = self.count - 1
	present[v] = nil
end

M.remove = remove

---@param self silly.adt.list
function M:popfront()
	local head = self.head
	if head ~= nil then
		remove(self, head)
	end
	return head
end

---@param self silly.adt.list
function M:popback()
	local tail = self.tail
	if tail ~= nil then
		remove(self, tail)
	end
	return tail
end


---@param self silly.adt.list
function M:clear()
	self.head, self.tail = nil, nil
	local t = self.next
	for k, _ in pairs(t) do
		t[k] = nil
	end
	t = self.prev
	for k, _ in pairs(t) do
		t[k] = nil
	end
	t = self.present
	for k, _ in pairs(t) do
		t[k] = nil
	end
	self.count = 0
end

---@param self silly.adt.list
function M:size()
	return self.count
end

---@param self silly.adt.list
function M:front()
	return self.head
end

---@param self silly.adt.list
function M:back()
	return self.tail
end

---@param list silly.adt.list
---@param val any
local function value_iter(list, val)
	if val == nil then
		return list.head
	end
	return list.next[val]
end

---@param self silly.adt.list
function M:values()
	return value_iter, self, nil
end

return M