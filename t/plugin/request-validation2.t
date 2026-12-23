#
# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

use t::APISIX 'no_plan';

add_block_preprocessor(sub {
    my ($block) = @_;

    if (!defined $block->request) {
        $block->set_value("request", "GET /t");
    }

});

run_tests();

__DATA__

=== TEST 1: json body with duplicate key
--- config
    location /t {
        content_by_lua_block {
            local json = require("toolkit.json")
            local t = require("lib.test_admin").test
            local data = {
                plugins = {
                    ["request-validation"] = {
                        body_schema = {
                            type = "object",
                            properties = {
                                k = {pattern = "^good$"}
                            }
                        }
                    }
                },
                upstream = {
                    nodes = {
                        ["127.0.0.1:1980"] = 1
                    },
                    type = "roundrobin"
                },
                uri = "/echo"
            }
            local code, body = t('/apisix/admin/routes/1',
                 ngx.HTTP_PUT,
                 json.encode(data)
            )

            if code >= 300 then
                ngx.status = code
            end
            ngx.say(body)
        }
    }
--- response_body
passed



=== TEST 2: hit
--- request
POST /echo
{"k":"bad","k":"good"}
--- response_body chomp
{"k":"good"}



=== TEST 3: add routes with the default, a custom and no limit on the form fields
--- config
    location /t {
        content_by_lua_block {
            local json = require("toolkit.json")
            local t = require("lib.test_admin").test
            local routes = {
                {uri = "/default"},
                {uri = "/custom", max_req_post_args = 3, rejected_code = 413,
                 rejected_msg = "too many fields"},
                {uri = "/unlimited", max_req_post_args = 0},
            }
            for id, route in ipairs(routes) do
                local code, body = t('/apisix/admin/routes/' .. id, ngx.HTTP_PUT, json.encode({
                    uri = route.uri,
                    plugins = {
                        ["proxy-rewrite"] = {uri = "/hello"},
                        ["request-validation"] = {
                            max_req_post_args = route.max_req_post_args,
                            rejected_code = route.rejected_code,
                            rejected_msg = route.rejected_msg,
                            body_schema = {
                                type = "object",
                                required = {"required_payload"},
                            },
                        },
                    },
                    upstream = {
                        type = "roundrobin",
                        nodes = {["127.0.0.1:1980"] = 1},
                    },
                }))
                if code >= 300 then
                    ngx.status = code
                    ngx.say(body)
                    return
                end
            end
            ngx.say("passed")
        }
    }
--- request
GET /t
--- response_body
passed



=== TEST 4: 10000 form fields are accepted by default
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request eval
"POST /default
required_payload=hello" . "&a=b" x 9999
--- response_body
hello world



=== TEST 5: more than 10000 form fields are rejected by default
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request eval
"POST /default
required_payload=hello" . "&a=b" x 10000
--- error_code: 400
--- response_body chomp
the form has more than 10000 fields
--- error_log
failed to decode the req body: the form has more than 10000 fields



=== TEST 6: as many form fields as the configured limit
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request
POST /custom
required_payload=hello&a=1&b=2
--- response_body
hello world



=== TEST 7: more form fields than the configured limit
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request
POST /custom
required_payload=hello&a=1&b=2&c=3
--- error_code: 413
--- response_body chomp
too many fields
--- error_log
failed to decode the req body: the form has more than 3 fields



=== TEST 8: empty form fields count towards the limit
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request
POST /custom
required_payload=hello&a=1&b=2&
--- error_code: 413
--- response_body chomp
too many fields
--- error_log
failed to decode the req body: the form has more than 3 fields



=== TEST 9: the limit does not apply to a JSON body
--- more_headers
Content-Type: application/json
--- request
POST /custom
{"required_payload":"hello","a":1,"b":2,"c":3}
--- response_body
hello world



=== TEST 10: max_req_post_args 0 means no limit
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request eval
"POST /unlimited
" . "a=b&" x 10000 . "required_payload=hello"
--- response_body
hello world



=== TEST 11: max_req_post_args must be a non-negative 32-bit integer
--- config
    location /t {
        content_by_lua_block {
            local plugin = require("apisix.plugins.request-validation")
            for _, limit in ipairs({-1, 0, 2147483647, 4294967297}) do
                local ok, err = plugin.check_schema({
                    body_schema = {type = "object"},
                    max_req_post_args = limit,
                })
                ngx.say(ok, " ", err)
            end
        }
    }
--- request
GET /t
--- response_body
false property "max_req_post_args" validation failed: expected -1 to be at least 0
true nil
true nil
false property "max_req_post_args" validation failed: expected 4294967297 to be at most 2147483647



=== TEST 12: a configuration without max_req_post_args uses the default
--- config
    location /t {
        content_by_lua_block {
            -- the configuration is not checked against the schema here, so the
            -- default is not filled in
            local plugin = require("apisix.plugins.request-validation")
            local conf = {body_schema = {type = "object"}, rejected_code = 400}
            local code, err = plugin.rewrite(conf, {var = ngx.var})
            ngx.say(code, " ", err)
        }
    }
--- more_headers
Content-Type: application/x-www-form-urlencoded
--- request eval
"POST /t
a=b" . "&a=b" x 10000
--- response_body
400 the form has more than 10000 fields
--- error_log
failed to decode the req body: the form has more than 10000 fields
