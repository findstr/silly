#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <lua.h>
#include <lualib.h>
#include <lauxlib.h>

#include "silly.h"
#include "binary.h"
#include "field_type.h"
#include "lua_buffer_ex.h"

#define COM_QUERY 0x03
#define COM_PING 0x0e
#define COM_STMT_PREPARE 0x16
#define COM_STMT_EXECUTE 0x17
#define COM_STMT_CLOSE 0x19
#define COM_STMT_RESET 0x1a

#define COLUMN_DEF_NAME		1
#define COLUMN_DEF_FIELD_TYPE 	2
#define COLUMN_DEF_FIELD_FLAGS  3

enum UPVAL {
	UPVAL_OK = 1,
	UPVAL_ERR,
	UPVAL_EOF,
	UPVAL_LOCAL_INFILE,
	UPVAL_TYPE,
	UPVAL_AFFECTED_ROWS,
	UPVAL_LAST_INSERT_ID,
	UPVAL_SERVER_STATUS,
	UPVAL_WARNING_COUNT,
	UPVAL_MESSAGE,
	UPVAL_ERRNO,
	UPVAL_SQLSTATE,
	UPVAL_FILENAME,
	UPVAL_STATUS_FLAGS,
	UPVAL_MAX,
};

/// parse_lenenc(data: string, pos: integer?): integer?, integer?, string?
static int lparse_lenenc(lua_State *L)
{
	int is_null;
	lua_Integer v;
	lua_Integer pos;
	struct binary chk;
	binary_check(L, &chk, "parse_lenenc");
	pos = luaL_optinteger(L, 2, 1);
	luaL_argcheck(L, pos > 0, 2, "position must be positive");
	binary_seek(&chk, pos - 1, "read_lenenc");
	v = binary_read_lenenc(&chk, &is_null);
	if (chk.err) {
		lua_pushnil(L);
		lua_pushnil(L);
		binary_push_error(&chk);
		return 3;
	}
	if (is_null) {
		lua_pushnil(L);
	} else {
		lua_pushinteger(L, v);
	}
	lua_pushinteger(L, chk.pos + 1); // lua index start from 1
	return 2;
}

/// to_ok_packet(packet: string)
static int lparse_ok_packet(lua_State *L)
{
	struct binary chk;
	lua_Integer affected_rows, last_insert_id, server_status, warning_count;
	const char *message = NULL;
	size_t len;
	binary_check(L, &chk, "parse_ok_packet");
	binary_header(&chk, 0x00);
	affected_rows = binary_read_lenenc(&chk, NULL);
	last_insert_id = binary_read_lenenc(&chk, NULL);
	server_status = binary_read_uint16le(&chk);
	warning_count = binary_read_uint16le(&chk);
	if (binary_remaining(&chk))
		message = binary_read_string(&chk, &len);
	if (chk.err) {
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	/// t = {}
	lua_createtable(L, 0, 5);
	/// t.type = "OK"
	lua_pushvalue(L, lua_upvalueindex(UPVAL_TYPE));
	lua_pushvalue(L, lua_upvalueindex(UPVAL_OK));
	lua_settable(L, -3);
	/// t.affected_rows = affected_rows
	lua_pushvalue(L, lua_upvalueindex(UPVAL_AFFECTED_ROWS));
	lua_pushinteger(L, affected_rows);
	lua_settable(L, -3);
	/// t.last_insert_id = last_insert_id
	lua_pushvalue(L, lua_upvalueindex(UPVAL_LAST_INSERT_ID));
	lua_pushinteger(L, last_insert_id);
	lua_settable(L, -3);
	/// t.server_status = server_status
	lua_pushvalue(L, lua_upvalueindex(UPVAL_SERVER_STATUS));
	lua_pushinteger(L, server_status);
	lua_settable(L, -3);
	/// t.warning_count = warning_count
	lua_pushvalue(L, lua_upvalueindex(UPVAL_WARNING_COUNT));
	lua_pushinteger(L, warning_count);
	lua_settable(L, -3);
	if (message) {
		/// t.message = message
		lua_pushvalue(L, lua_upvalueindex(UPVAL_MESSAGE));
		lua_pushlstring(L, message, len);
		lua_settable(L, -3);
	}
	return 1;
}

/// parse_eof_packet(packet: string)
static int lparse_eof_packet(lua_State *L)
{
	struct binary chk;
	lua_Integer warning_count, status_flags;
	binary_check(L, &chk, "parse_eof_packet");
	binary_header(&chk, 0xfe);
	warning_count = binary_read_uint16le(&chk);
	status_flags = binary_read_uint16le(&chk);
	if (!chk.err && binary_remaining(&chk))
		chk.err = "trailing EOF packet data";
	if (chk.err) {
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	/// t = {}
	lua_createtable(L, 0, 3);
	/// t.type = "EOF"
	lua_pushvalue(L, lua_upvalueindex(UPVAL_TYPE));
	lua_pushvalue(L, lua_upvalueindex(UPVAL_EOF));
	lua_settable(L, -3);
	/// t.warning_count = warning_count
	lua_pushvalue(L, lua_upvalueindex(UPVAL_WARNING_COUNT));
	lua_pushinteger(L, warning_count);
	lua_settable(L, -3);
	/// t.status_flags = status_flags
	lua_pushvalue(L, lua_upvalueindex(UPVAL_STATUS_FLAGS));
	lua_pushinteger(L, status_flags);
	lua_settable(L, -3);
	return 1;
}

/// to_local_infile_packet(packet: string)
static int lparse_local_infile_packet(lua_State *L)
{
	struct binary chk;
	binary_check(L, &chk, "parse_local_infile_packet");
	binary_header(&chk, 0xfb);
	if (chk.err) {
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	/// t = {}
	lua_createtable(L, 0, 2);
	/// t.type = "LOCAL_INFILE"
	lua_pushvalue(L, lua_upvalueindex(UPVAL_TYPE));
	lua_pushvalue(L, lua_upvalueindex(UPVAL_LOCAL_INFILE));
	lua_settable(L, -3);
	/// t.filename = filename
	lua_pushvalue(L, lua_upvalueindex(UPVAL_FILENAME));
	lua_pushlstring(L, (const char *)chk.data + chk.pos, binary_remaining(&chk));
	lua_settable(L, -3);
	return 1;
}

/// to_err_packet(packet: string)
static int lparse_err_packet(lua_State *L)
{
	struct binary chk;
	lua_Integer errn;
	binary_check(L, &chk, "parse_err_packet");
	binary_header(&chk, 0xff);
	errn = binary_read_uint16le(&chk);
	// The client does not negotiate MariaDB progress reporting.
	if (errn == 0xffff)
		chk.err = "unexpected progress packet";
	if (chk.err) {
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	/// t = {}
	lua_createtable(L, 0, 4);
	/// t.type = "ERR"
	lua_pushvalue(L, lua_upvalueindex(UPVAL_TYPE));
	lua_pushvalue(L, lua_upvalueindex(UPVAL_ERR));
	lua_settable(L, -3);
	/// t.errno = errn
	lua_pushvalue(L, lua_upvalueindex(UPVAL_ERRNO));
	lua_pushinteger(L, errn);
	lua_settable(L, -3);
	if (binary_peek(&chk) == '#') {
		const uint8_t *state = binary_take(&chk, 6, "sqlstate");
		if (!state) {
			lua_pushnil(L);
			binary_push_error(&chk);
			return 2;
		}
		/// t.sqlstate = sqlstate
		lua_pushvalue(L, lua_upvalueindex(UPVAL_SQLSTATE));
		lua_pushlstring(L, (const char *)state + 1, 5);
		lua_settable(L, -3);
	}
	/// t.message = message
	lua_pushvalue(L, lua_upvalueindex(UPVAL_MESSAGE));
	lua_pushlstring(L, (const char *)chk.data + chk.pos, binary_remaining(&chk));
	lua_settable(L, -3);
	return 1;
}

/// parse_column_def(data: string) col
static int lparse_column_def(lua_State *L)
{
	struct binary chk;
	const char *name;
	size_t namelen;
	lua_Integer field_type, field_flags;
	binary_check(L, &chk, "parse_column_def");
	binary_read_string(&chk, NULL); // catalog
	binary_read_string(&chk, NULL); // schema
	binary_read_string(&chk, NULL); // table alias
	binary_read_string(&chk, NULL); // table
	name = binary_read_string(&chk, &namelen);
	binary_read_string(&chk, NULL); // original column name
	if (binary_read_lenenc(&chk, NULL) != 12 && !chk.err)
		chk.err = "invalid column definition length";
	binary_read_uint16le(&chk); // charset
	binary_read_uint32le(&chk); // max_column_size
	field_type = binary_read_uint8(&chk);
	field_flags = binary_read_uint16le(&chk);
	binary_read_uint8(&chk); // decimals
	binary_take(&chk, 2, "filler");
	if (chk.err) {
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	lua_createtable(L, 3, 0);
	lua_pushlstring(L, name, namelen);
	lua_rawseti(L, -2, COLUMN_DEF_NAME);
	lua_pushinteger(L, field_type);
	lua_rawseti(L, -2, COLUMN_DEF_FIELD_TYPE);
	lua_pushinteger(L, field_flags);
	lua_rawseti(L, -2, COLUMN_DEF_FIELD_FLAGS);
	return 1;
}

static inline void parse_timestamp(lua_State *L, struct binary *chk, int is_date)
{
	int n;
	char buf[32];
	lua_Integer len;
	uint16_t year;
	uint8_t month, day, hour, minute, second;
	uint32_t microsecond;
	len = binary_read_uint8(chk);
	if (chk->err) {
		return;
	}
	if (len == 0) {
		if (is_date) {
			lua_pushliteral(L, "0000-00-00");
		} else {
			lua_pushliteral(L, "0000-00-00 00:00:00");
		}
		return;
	}
	if (len != 4 && len != 7 && len != 11) {
		chk->err = "invalid timestamp length";
		return;
	}
	year = binary_read_uint16le(chk);
	month = binary_read_uint8(chk);
	day = binary_read_uint8(chk);
	switch (len) {
	case 4:
		n = snprintf(buf, sizeof(buf),
			is_date ? "%04d-%02d-%02d" : "%04d-%02d-%02d 00:00:00",
			year, month, day);
		break;
	case 7:
		hour = binary_read_uint8(chk);
		minute = binary_read_uint8(chk);
		second = binary_read_uint8(chk);
		n = snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d:%02d",
			year, month, day, hour, minute, second);
		break;
	case 11:
		hour = binary_read_uint8(chk);
		minute = binary_read_uint8(chk);
		second = binary_read_uint8(chk);
		microsecond = binary_read_uint32le(chk);
		n = snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d:%02d.%06u",
			year, month, day, hour, minute, second, microsecond);
		break;
	default:
		return;
	}
	if (chk->err) {
		return;
	}
	if (n < 0 || (size_t)n >= sizeof(buf)) {
		chk->err = "timestamp is too long";
		return;
	}
	lua_pushlstring(L, buf, n);
	return;
}

static inline void parse_time(lua_State *L, struct binary *chk)
{
	int len;
	uint8_t is_neg;
	uint32_t days;
	uint32_t hour;
	uint8_t minute;
	uint8_t second;
	char output[32];
	size_t output_len;
	len = binary_read_uint8(chk);
	if (chk->err) {
		return;
	}
	if (len == 0) {
		lua_pushliteral(L, "00:00:00");
		return;
	}
	if (len != 8 && len != 12) {
		chk->err = "invalid time length";
		return;
	}
	is_neg = binary_read_uint8(chk);
	days = binary_read_uint32le(chk);
	hour = binary_read_uint8(chk);
	minute = binary_read_uint8(chk);
	second = binary_read_uint8(chk);
	output_len = 0;
	if (is_neg) {
		output[0] = '-';
		output_len++;
	}
	hour += days * 24;
	if (len > 8 && output_len < sizeof(output)) {
		uint32_t microsecond = binary_read_uint32le(chk);
		output_len += snprintf(output + output_len, sizeof(output) - output_len,
			"%u:%02u:%02u.%06u", hour, minute, second, microsecond);
	} else {
		output_len += snprintf(output + output_len, sizeof(output) - output_len,
			"%u:%02u:%02u", hour, minute, second);
	}
	if (chk->err) {
		return;
	}
	lua_pushlstring(L, output, output_len);
}

static inline void parse_field(struct binary *chk, lua_Integer field_type, lua_Integer field_flags)
{
	const char *str;
	size_t len;
	lua_State *L = chk->L;
	int is_signed = (field_flags & FIELD_FLAG_UNSIGNED) == 0;
	switch (field_type) {
	case MYSQL_TYPE_TINY:
		if (is_signed) {
			lua_pushinteger(L, binary_read_int8(chk));
		} else {
			lua_pushinteger(L, binary_read_uint8(chk));
		}
		break;
	case MYSQL_TYPE_SHORT:
	case MYSQL_TYPE_YEAR:
		if (is_signed) {
			lua_pushinteger(L, binary_read_int16le(chk));
		} else {
			lua_pushinteger(L, binary_read_uint16le(chk));
		}
		break;
	case MYSQL_TYPE_INT24:
	case MYSQL_TYPE_LONG:
		if (is_signed) {
			lua_pushinteger(L, binary_read_int32le(chk));
		} else {
			lua_pushinteger(L, binary_read_uint32le(chk));
		}
		break;
	case MYSQL_TYPE_FLOAT:
		lua_pushnumber(L, binary_read_float32le(chk));
		break;
	case MYSQL_TYPE_DOUBLE:
		lua_pushnumber(L, binary_read_float64le(chk));
		break;
	case MYSQL_TYPE_LONGLONG:
		if (is_signed) {
			lua_pushinteger(L, binary_read_int64le(chk));
		} else {
			lua_pushinteger(L, binary_read_uint64le(chk));
		}
		break;
	case MYSQL_TYPE_NULL:
		lua_pushnil(L);
		break;
	case MYSQL_TYPE_DATE:
		parse_timestamp(L, chk, 1);
		break;
	case MYSQL_TYPE_TIMESTAMP:
	case MYSQL_TYPE_DATETIME:
		parse_timestamp(L, chk, 0);
		break;
	case MYSQL_TYPE_TIME:
		parse_time(L, chk);
		break;
	case MYSQL_TYPE_NEWDATE:
	case MYSQL_TYPE_VARCHAR:
	case MYSQL_TYPE_BIT:
	case MYSQL_TYPE_JSON:
	case MYSQL_TYPE_NEWDECIMAL:
	case MYSQL_TYPE_ENUM:
	case MYSQL_TYPE_SET:
	case MYSQL_TYPE_TINY_BLOB:
	case MYSQL_TYPE_MEDIUM_BLOB:
	case MYSQL_TYPE_LONG_BLOB:
	case MYSQL_TYPE_BLOB:
	case MYSQL_TYPE_VAR_STRING:
	case MYSQL_TYPE_STRING:
	case MYSQL_TYPE_GEOMETRY:
		str = binary_read_string(chk, &len);
		if (str)
			lua_pushlstring(L, str, len);
		break;
	default:
		chk->err = "invalid field type";
	}
}

// parse_row_data_binary(data:string, def:column_def[])
static int lparse_row_data_binary(lua_State *L)
{
	int stk_def = 2;
	struct binary chk;
	lua_Integer i;
	lua_Integer ncols;
	lua_Integer null_bytes;
	const uint8_t *null_map;
	binary_check(L, &chk, "parse_row_data_binary");
	binary_header(&chk, 0x00);
	ncols = lua_rawlen(L, stk_def);
	// The first two bits are reserved.
	null_bytes = (ncols + 7 + 2) / 8;
	null_map = binary_take(&chk, null_bytes, "NULL bitmap");
	if (!null_map) {
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	lua_createtable(L, 0, ncols);
	for (i = 0; i < ncols; i++) {
		lua_Integer field_type;
		lua_Integer field_flags;
		int bits = i + 2;
		int byte = bits / 8;
		int bit = bits % 8;
		if (null_map[byte] & (1 << bit)) { // null
			continue;
		}
		lua_rawgeti(L, stk_def, i + 1);	//col def
		lua_rawgeti(L, -1, COLUMN_DEF_FIELD_TYPE);
		field_type = lua_tointeger(L, -1);
		lua_rawgeti(L, -2, COLUMN_DEF_FIELD_FLAGS);
		field_flags = lua_tointeger(L, -1);
		lua_pop(L, 2);
		lua_rawgeti(L, -1, COLUMN_DEF_NAME);
		parse_field(&chk, field_type, field_flags);
		if (chk.err) {
			lua_pushnil(L);
			binary_push_error(&chk);
			return 2;
		}
		lua_settable(L, -4);
		lua_pop(L, 1);
	}
	if (binary_remaining(&chk)) {
		chk.err = "trailing binary row data";
		lua_pushnil(L);
		binary_push_error(&chk);
		return 2;
	}
	return 1;
}

static inline void add_params(luaL_Buffer *b, int arg_start, int arg_num)
{
	lua_Integer null_count;
	size_t null_offset;
	size_t types_offset;
	uint8_t *null_map;
	uint8_t *types_buf;
	// null map
	null_count = (arg_num + 7) / 8;
	null_offset = luaL_bufflen(b);
	null_map = (uint8_t *)luaL_prepbuffsize(b, null_count);
	luaL_addsize(b, null_count);
	memset(null_map, 0, null_count);
	// send server type
	luaL_addchar(b, 0x01);
	types_offset = luaL_bufflen(b);
	types_buf = (uint8_t *)luaL_prepbuffsize(b, arg_num * 2);
	luaL_addsize(b, arg_num * 2);
	memset(types_buf, 0, arg_num * 2);
	// byte<1> field type, byte<1> param flags
	for (lua_Integer i = 0; i < arg_num; i++) {
		uint8_t *base;
		int stk = i + arg_start;
		int type = lua_type(b->L, stk);
		base = (uint8_t *)luaL_buffaddr(b);
		null_map = base + null_offset;
		types_buf = base + types_offset;
		switch (type) {
		case LUA_TNUMBER:
			if (lua_isinteger(b->L, stk)) {
				types_buf[i * 2] = MYSQL_TYPE_LONGLONG;
				luaL_addint8(b, lua_tointeger(b->L, stk));
			} else {
				types_buf[i * 2] = MYSQL_TYPE_DOUBLE;
				luaL_adddouble(b, lua_tonumber(b->L, stk));
			}
			break;
		case LUA_TSTRING:
			types_buf[i * 2] = MYSQL_TYPE_VARCHAR;
			luaL_addlenenc_string(b, stk);
			break;
		case LUA_TBOOLEAN:
			types_buf[i * 2] = MYSQL_TYPE_TINY;
			luaL_addchar(b, lua_toboolean(b->L, stk) ? 0x01 : 0x00);
			break;
		case LUA_TNIL:
			types_buf[i * 2] = MYSQL_TYPE_NULL;
			null_map[i / 8] |= (1 << (i % 8));
			break;
		default:
			luaL_error(b->L, "invalid parameter type: %s",
				   lua_typename(b->L, type));
		}
	}
}

/// compose_stmt_execute(prepare_id: number, param_count: number, cursor_type: number, params: varargs)
static int lcompose_stmt_execute(lua_State *L)
{
	int arg_start = 4;
	luaL_Buffer b;
	lua_Integer prepare_id = luaL_checkinteger(L, 1);
	lua_Integer param_count = luaL_checkinteger(L, 2);
	lua_Integer cursor_type = luaL_checkinteger(L, 3);
	lua_Integer arg_num = lua_gettop(L) - arg_start + 1;
	if (arg_num != param_count) {
		return luaL_error(L, "require param_count: %I get arg_num: %I",
				  param_count, arg_num);
	}
	luaL_buffinit(L, &b);
	// header
	luaL_addchar(&b, COM_STMT_EXECUTE);
	luaL_addint4(&b, prepare_id);
	luaL_addchar(&b, cursor_type);
	luaL_addint4(&b, 0x01);
	if (arg_num > 0) {
		add_params(&b, arg_start, arg_num);
	}
	luaL_pushresult(&b);
	return 1;
}

SILLY_MOD_API int luaopen_silly_store_mysql_c(lua_State *L)
{
	luaL_Reg tbl[] = {
		{ "parse_lenenc",              lparse_lenenc              },
		{ "parse_ok_packet",           lparse_ok_packet           },
		{ "parse_eof_packet",          lparse_eof_packet          },
		{ "parse_local_infile_packet", lparse_local_infile_packet },
		{ "parse_err_packet",          lparse_err_packet          },
		{ "parse_column_def",          lparse_column_def          },
		{ "parse_row_data_binary",     lparse_row_data_binary     },
		{ "compose_stmt_execute",      lcompose_stmt_execute      },
		{ NULL,			NULL                       },
	};
	luaL_newlibtable(L, tbl);
	// all functions upvalue
	lua_pushliteral(L, "OK");
	lua_pushliteral(L, "ERR");
	lua_pushliteral(L, "EOF");
	lua_pushliteral(L, "LOCAL_INFILE");
	lua_pushliteral(L, "type");
	lua_pushliteral(L, "affected_rows");
	lua_pushliteral(L, "last_insert_id");
	lua_pushliteral(L, "server_status");
	lua_pushliteral(L, "warning_count");
	lua_pushliteral(L, "message");
	lua_pushliteral(L, "errno");
	lua_pushliteral(L, "sqlstate");
	lua_pushliteral(L, "filename");
	lua_pushliteral(L, "status_flags");
	luaL_setfuncs(L, tbl, UPVAL_MAX - 1);
	return 1;
}
