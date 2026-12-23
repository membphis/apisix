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
# The size of a message is checked before it is read into memory, by either
# transport.
#
use t::APISIX 'no_plan';

repeat_each(1);
no_long_string();
no_shuffle();
no_root_location();

add_block_preprocessor(sub {
    my ($block) = @_;

    if (!$block->request && !$block->pipelined_requests) {
        $block->set_value("request", "GET /t");
    }

    if (!$block->error_log && !$block->no_error_log) {
        $block->set_value("no_error_log", "[error]\n[alert]");
    }

    my $http_config = $block->http_config // <<_EOC_;
    server {
        listen 11530;

        location / {
            content_by_lua_block {
                require("lib.openapi_to_mcp_fixture").serve()
            }
        }
    }
_EOC_

    $block->set_value("http_config", $http_config);
});

run_tests;

__DATA__

=== TEST 1: max_req_body_size defaults to 64 MiB and has to be positive
--- config
    location /t {
        content_by_lua_block {
            local plugin = require("apisix.plugins.openapi-to-mcp")
            local function check(max_req_body_size)
                local conf = {
                    max_req_body_size = max_req_body_size,
                    base_url = "http://127.0.0.1:11530",
                    openapi_url = "http://127.0.0.1:11530/openapi.json",
                }
                local ok, err = plugin.check_schema(conf)
                ngx.say(ok and conf.max_req_body_size or err)
            end

            check()
            check(0)
        }
    }
--- response_body
67108864
property "max_req_body_size" validation failed: expected 0 to be at least 1



=== TEST 2: a route for each transport, with a small max_req_body_size
--- config
    location /t {
        content_by_lua_block {
            local ok = require("lib.openapi_to_mcp_fixture").put_routes({
                { 1, "/mcp", {
                    transport = "streamable_http",
                    max_req_body_size = 40,
                    base_url = "http://127.0.0.1:11530",
                    openapi_url = "http://127.0.0.1:11530/openapi.json",
                } },
                { 2, "/mcp-sse", {
                    transport = "sse",
                    max_req_body_size = 40,
                    base_url = "http://127.0.0.1:11530",
                    openapi_url = "http://127.0.0.1:11530/openapi.json",
                } },
            })
            if ok then ngx.say("passed") end
        }
    }
--- response_body
passed



=== TEST 3: streamable_http answers a message of exactly max_req_body_size
--- request
POST /mcp
{"jsonrpc":"2.0","id":1,"method":"ping"}
--- more_headers
Content-Type: application/json
Accept: application/json, text/event-stream
--- response_body eval
qr/"result":\{\}/



=== TEST 4: streamable_http rejects a message one byte over it
--- request
POST /mcp
{"jsonrpc":"2.0","id":12,"method":"ping"}
--- more_headers
Content-Type: application/json
Accept: application/json, text/event-stream
--- error_code: 413
--- response_headers
Content-Type: application/json
--- response_body eval
qr/(?=.*"code":-32000)(?=.*"id":null).*Payload Too Large: request body exceeds 40 bytes/
--- error_log
request size 41 is greater than the maximum size 40 allowed



=== TEST 5: streamable_http rejects it when it is file-backed without Content-Length
--- config
    client_body_in_file_only clean;
--- request eval
my $body = '{"jsonrpc":"2.0","id":12,"method":"ping"}';
"POST /mcp\n" . sprintf("%x\r\n%s\r\n0\r\n\r\n", length($body), $body)
--- more_headers
Content-Type: application/json
Accept: application/json, text/event-stream
Transfer-Encoding: chunked
--- error_code: 413
--- error_log
attempt to read body from file
request size 41 is greater than the maximum size 40 allowed



=== TEST 6: sse passes a message of exactly max_req_body_size on to the session check
--- request
POST /mcp-sse
{"jsonrpc":"2.0","id":1,"method":"ping"}
--- more_headers
Content-Type: application/json
--- error_code: 400
--- response_body eval
qr/Missing or invalid sessionId parameter/



=== TEST 7: sse rejects a message one byte over it, ahead of that check
--- request
POST /mcp-sse
{"jsonrpc":"2.0","id":12,"method":"ping"}
--- more_headers
Content-Type: application/json
--- error_code: 413
--- response_headers
Content-Type: application/json
--- response_body eval
qr/(?=.*"code":-32000)(?=.*"id":null).*Payload Too Large: message body exceeds 40 bytes/
--- error_log
request size 41 is greater than the maximum size 40 allowed



=== TEST 8: sse rejects it when it is file-backed without Content-Length
--- config
    client_body_in_file_only clean;
--- request eval
my $body = '{"jsonrpc":"2.0","id":12,"method":"ping"}';
"POST /mcp-sse\n" . sprintf("%x\r\n%s\r\n0\r\n\r\n", length($body), $body)
--- more_headers
Content-Type: application/json
Transfer-Encoding: chunked
--- error_code: 413
--- error_log
attempt to read body from file
request size 41 is greater than the maximum size 40 allowed



=== TEST 9: an unparsable message within max_req_body_size is still a 400
--- pipelined_requests eval
["POST /mcp\n{", "POST /mcp-sse\n{"]
--- more_headers
Content-Type: application/json
Accept: application/json, text/event-stream
--- error_code eval
[400, 400]
--- response_body eval
[qr/Parse error: Invalid JSON-RPC message/, qr/invalid message body/]
