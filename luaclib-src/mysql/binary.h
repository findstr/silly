#ifndef __BINARY_H__
#define __BINARY_H__

#include <stdint.h>
#include <stddef.h>
#include <lua.h>
#include <lauxlib.h>

#include "lenenc.h"

struct binary {
	lua_State *L;
	const char *prompt;
	const char *err;
	const uint8_t *data;
	size_t len;
	size_t pos;
};

static inline void binary_push_error(const struct binary *chk)
{
	lua_pushfstring(chk->L, "%s at offset %I of %I (%s)", chk->prompt,
			(lua_Integer)chk->pos, (lua_Integer)chk->len, chk->err);
}

static inline size_t binary_remaining(const struct binary *chk)
{
	return chk->len - chk->pos;
}

// Return the next byte or -1 without advancing the cursor or setting an error.
static inline int binary_peek(const struct binary *chk)
{
	if (chk->err || !binary_remaining(chk))
		return -1;
	return chk->data[chk->pos];
}

// Keep the first failure and leave the cursor at the failed read.
static inline const uint8_t *binary_take_err(struct binary *chk, lua_Unsigned len, const char *err)
{
	const uint8_t *ptr;
	if (chk->err)
		return NULL;
	if (len > binary_remaining(chk)) {
		chk->err = err;
		return NULL;
	}
	ptr = chk->data + chk->pos;
	chk->pos += (size_t)len;
	return ptr;
}

#define BINARY_RANGE_ERROR(name) name " pos out of range"
#define binary_take(chk, len, name) \
	binary_take_err((chk), (len), BINARY_RANGE_ERROR(name))
#define binary_seek(chk, offset, name) \
	binary_seek_err((chk), (offset), BINARY_RANGE_ERROR(name))

// 1 byte
static inline lua_Integer binary_read_uint8(struct binary *chk)
{
	const uint8_t *ptr = binary_take(chk, 1, "read_uint8");
	if (!ptr)
		return 0;
	return ptr[0];
}

static inline lua_Integer binary_read_int8(struct binary *chk)
{
	lua_Integer v = binary_read_uint8(chk);
	return (int8_t)v;
}

// 2 bytes
static inline lua_Integer binary_read_uint16le(struct binary *chk)
{
	const uint8_t *ptr = binary_take(chk, 2, "read_uint16le");
	if (!ptr)
		return 0;
	return (uint64_t)ptr[0] | ((uint64_t)ptr[1] << 8);
}

static inline lua_Integer binary_read_int16le(struct binary *chk)
{
	lua_Integer v = binary_read_uint16le(chk);
	return (int16_t)v;
}

// 3 bytes
static inline lua_Integer binary_read_uint24le(struct binary *chk)
{
	const uint8_t *ptr = binary_take(chk, 3, "read_uint24le");
	if (!ptr)
		return 0;
	return (uint64_t)ptr[0] | ((uint64_t)ptr[1] << 8) |
	       ((uint64_t)ptr[2] << 16);
}

// 4 bytes
static inline lua_Integer binary_read_uint32le(struct binary *chk)
{
	const uint8_t *ptr = binary_take(chk, 4, "read_uint32le");
	if (!ptr)
		return 0;
	return (lua_Unsigned)ptr[0] | ((lua_Unsigned)ptr[1] << 8) |
	       ((lua_Unsigned)ptr[2] << 16) | ((lua_Unsigned)ptr[3] << 24);
}

static inline lua_Integer binary_read_int32le(struct binary *chk)
{
	lua_Integer v = binary_read_uint32le(chk);
	return (int32_t)v;
}

// 8 bytes
static inline lua_Integer binary_read_uint64le(struct binary *chk)
{
	const uint8_t *ptr = binary_take(chk, 8, "read_uint64le");
	if (!ptr)
		return 0;
	return (uint64_t)ptr[0] | ((uint64_t)ptr[1] << 8) |
	       ((uint64_t)ptr[2] << 16) | ((uint64_t)ptr[3] << 24) |
	       ((uint64_t)ptr[4] << 32) | ((uint64_t)ptr[5] << 40) |
	       ((uint64_t)ptr[6] << 48) | ((uint64_t)ptr[7] << 56);
}

static inline lua_Integer binary_read_int64le(struct binary *chk)
{
	lua_Integer v = binary_read_uint64le(chk);
	return (int64_t)v;
}

static inline lua_Number binary_read_float32le(struct binary *chk)
{
	union {
		uint32_t i;
		float f;
	} u;
	u.i = binary_read_uint32le(chk);
	return u.f;
}

static inline lua_Number binary_read_float64le(struct binary *chk)
{
	union {
		uint64_t i;
		double d;
	} u;
	u.i = binary_read_uint64le(chk);
	return u.d;
}

static inline void binary_header(struct binary *chk, uint8_t header)
{
	const uint8_t *ptr = binary_take(chk, 1, "packet header");
	if (ptr && *ptr != header)
		chk->err = "invalid packet header";
}

static inline void binary_check(lua_State *L, struct binary *chk,
	const char *prompt)
{
	chk->L = L;
	chk->prompt = prompt;
	chk->err = NULL;
	chk->data = (const uint8_t *)luaL_checklstring(L, 1, &chk->len);
	chk->pos = 0;
}

// Advance to a readable byte.
static inline void binary_seek_err(struct binary *chk, lua_Unsigned offset, const char *err)
{
	if (chk->err)
		return;
	if (offset >= binary_remaining(chk)) {
		chk->err = err;
		return;
	}
	chk->pos += (size_t)offset;
}

static inline lua_Integer binary_read_lenenc(struct binary *chk, int *is_null)
{
	uint8_t first;
	const uint8_t *ptr = binary_take(chk, 1, "read_lenenc");
	if (is_null)
		*is_null = 0;
	if (!ptr)
		return 0;
	first = *ptr;
	if (first < LENENC_NULL) {
		return first;
	}
	switch (first) {
	case LENENC_NULL:
		if (is_null)
			*is_null = 1;
		else
			chk->err = "read_lenenc is null";
		return 0;
	case LENENC_2BYTES: // 2 bytes
		return binary_read_uint16le(chk);
	case LENENC_3BYTES: // 3 bytes
		return binary_read_uint24le(chk);
	case LENENC_8BYTES: // 8 bytes
		return binary_read_uint64le(chk);
	default:
		chk->err = "invalid lenenc";
		return 0;
	}
}

static inline const char *binary_read_string(struct binary *chk, size_t *len)
{
	lua_Unsigned n = binary_read_lenenc(chk, NULL);
	const uint8_t *ptr = binary_take(chk, n, "lenenc_string");
	if (ptr && len)
		*len = (size_t)n;
	return (const char *)ptr;
}

#endif
