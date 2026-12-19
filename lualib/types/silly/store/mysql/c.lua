---@meta silly.store.mysql.c

---@class silly.store.mysql.packet.ok
---@field type "OK"
---@field affected_rows integer
---@field last_insert_id integer
---@field server_status integer
---@field warning_count integer
---@field message string?

---@class silly.store.mysql.packet.err
---@field type "ERR"
---@field errno integer? # The driver also uses this type for local errors.
---@field sqlstate string?
---@field message string

---@class silly.store.mysql.packet.eof
---@field type "EOF"
---@field warning_count integer
---@field status_flags integer

---@class silly.store.mysql.packet.local_infile
---@field type "LOCAL_INFILE"
---@field filename string

---@class silly.store.mysql.column_def
---@field [1] string  # Column name
---@field [2] integer # Field type
---@field [3] integer # Field flags

---@class silly.store.mysql.row
---@field [string] string|number|nil # SQL NULL columns have no entry.

---@alias silly.store.mysql.param string|number|boolean|nil

---@class silly.store.mysql.c
local M = {}

---Read a length-encoded integer. SQL NULL still advances the position.
---@param data string
---@param pos? integer Starting byte, counting from 1 (default 1).
---@return integer? value
---@return integer? next_pos
---@return string? err
function M.parse_lenenc(data, pos) end

---@param packet string
---@return silly.store.mysql.packet.ok? result
---@return string? err
function M.parse_ok_packet(packet) end

---@param packet string
---@return silly.store.mysql.packet.eof? result
---@return string? err
function M.parse_eof_packet(packet) end

---@param packet string
---@return silly.store.mysql.packet.local_infile? result
---@return string? err
function M.parse_local_infile_packet(packet) end

---@param packet string
---@return silly.store.mysql.packet.err? result
---@return string? err
function M.parse_err_packet(packet) end

---@param data string
---@return silly.store.mysql.column_def? column
---@return string? err
function M.parse_column_def(data) end

---@param data string
---@param cols silly.store.mysql.column_def[]
---@return silly.store.mysql.row? row
---@return string? err
function M.parse_row_data_binary(data, cols) end

---Build a COM_STMT_EXECUTE payload. The argument count must match param_count.
---@param prepare_id integer
---@param param_count integer
---@param cursor_type integer
---@param ... silly.store.mysql.param
---@return string
function M.compose_stmt_execute(prepare_id, param_count, cursor_type, ...) end

return M
