--
-- Licensed to the Apache Software Foundation (ASF) under one or more
-- contributor license agreements.  See the NOTICE file distributed with
-- this work for additional information regarding copyright ownership.
-- The ASF licenses this file to You under the Apache License, Version 2.0
-- (the "License"); you may not use this file except in compliance with
-- the License.  You may obtain a copy of the License at
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.
--
local core          = require("apisix.core")
local secret        = require("apisix.secret")
local plugin_name   = "request-validation"
local ngx           = ngx
local type          = type

local DEFAULT_MAX_REQ_POST_ARGS = 10000

local schema = {
    type = "object",
    properties = {
        header_schema = {type = "object"},
        body_schema = {type = "object"},
        max_req_body_size = {
            type = "integer",
            minimum = 1,
            default = 67108864,
            description = "maximum request body size in bytes buffered into "
                       .. "memory; larger request bodies are rejected",
        },
        max_req_post_args = {
            type = "integer",
            minimum = 0,
            -- ngx.decode_args takes a 32-bit integer, a larger value wraps around
            maximum = 2147483647,
            default = DEFAULT_MAX_REQ_POST_ARGS,
            description = "maximum number of fields in a form request body, "
                       .. "empty fields included; forms with more fields are "
                       .. "rejected, 0 means no limit",
        },
        rejected_code = {type = "integer", minimum = 200, maximum = 599, default = 400},
        rejected_msg = {type = "string", minLength = 1, maxLength = 256}
    },
    anyOf = {
        {required = {"header_schema"}},
        {required = {"body_schema"}}
    }
}


local _M = {
    version = 0.1,
    priority = 2800,
    type = 'validation',
    name = plugin_name,
    schema = schema,
}


function _M.check_schema(conf)
    local ok, err = core.schema.check(schema, conf)
    if not ok then
        return false, err
    end

    if conf.body_schema and not secret.is_secret_ref(conf.body_schema) then
        ok, err = core.schema.valid(conf.body_schema)
        if not ok then
            return false, err
        end
    end

    if conf.header_schema and not secret.is_secret_ref(conf.header_schema) then
        ok, err = core.schema.valid(conf.header_schema)
        if not ok then
            return false, err
        end
    end

    return true, nil
end


function _M.rewrite(conf, ctx)
    local headers = core.request.headers(ctx)

    if conf.header_schema then
        local ok, err = core.schema.check_data(conf.header_schema, headers)
        if not ok then
            core.log.error("req schema validation failed", err)
            return conf.rejected_code, conf.rejected_msg or err
        end
    end

    if conf.body_schema then
        local req_body
        local body, err = core.request.get_body(conf.max_req_body_size)
        if not body then
            if err then
                core.log.error("failed to get body: ", err)
            end
            return conf.rejected_code, conf.rejected_msg
        end

        local body_is_json = true
        local content_type = headers["content-type"]
        -- a duplicated Content-Type is ambiguous: APISIX and the upstream may
        -- parse the body differently, bypassing validation. reject it.
        if type(content_type) == "table" then
            core.log.error("duplicated Content-Type header")
            return conf.rejected_code, conf.rejected_msg
        end

        if type(content_type) == "string"
            and core.string.has_prefix(
                content_type:lower(),
                "application/x-www-form-urlencoded"
            )
        then
            -- the body is decoded in one go without yielding, and the time and
            -- memory needed grow with the number of fields, so limit it.
            -- a configuration loaded before this plugin is hot reloaded may not
            -- have the option yet
            local max_args = conf.max_req_post_args or DEFAULT_MAX_REQ_POST_ARGS
            req_body, err = ngx.decode_args(body, max_args)
            if err == "truncated" then
                -- the upstream still gets the whole body, so don't validate
                -- only the first part of it
                req_body = nil
                err = "the form has more than " .. max_args .. " fields"
            end
            body_is_json = false
        else -- JSON as default
            req_body, err = core.json.decode(body)
        end

        if not req_body then
            core.log.error('failed to decode the req body: ', err)
            return conf.rejected_code, conf.rejected_msg or err
        end

        local ok, err = core.schema.check_data(conf.body_schema, req_body)
        if not ok then
            core.log.error("req schema validation failed: ", err)
            return conf.rejected_code, conf.rejected_msg or err
        end

        if body_is_json then
            -- ensure the JSON we check is the JSON we pass to the upstream,
            -- see https://bishopfox.com/blog/json-interoperability-vulnerabilities
            req_body = core.json.encode(req_body)
            ngx.req.set_body_data(req_body)
        end
    end
end

return _M
