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

repeat_each(1);
no_long_string();
no_root_location();

add_block_preprocessor(sub {
    my ($block) = @_;

    if (!$block->request) {
        $block->set_value("request", "GET /t");
    }

    my $extra_init_by_lua = <<'_EOC_';
    function set_limit(limit)
        local code, body = require("lib.test_admin").test(
            '/apisix/admin/plugin_metadata/kafka-logger', ngx.HTTP_PUT, {
                -- makes all the entries the same
                log_format = {host = "$host"},
                max_pending_entries = limit,
            })
        assert(code < 300, body)
    end

    function set_route(uri, port, conf)
        conf.brokers = {{host = "127.0.0.1", port = port}}
        conf.kafka_topic = "test2"
        conf.producer_type = "async"
        local code, body = require("lib.test_admin").test(
            '/apisix/admin/routes' .. uri, ngx.HTTP_PUT, {
                uri = uri,
                plugins = {["kafka-logger"] = conf},
                upstream = {nodes = {["127.0.0.1:1980"] = 1}, type = "roundrobin"},
            })
        assert(code < 300, body)
    end

    function get_producer(cluster_name)
        -- the async producer of a cluster_name is created only once
        return require("resty.kafka.producer"):new(
            {{host = "127.0.0.1", port = 9092}}, {producer_type = "async"}, cluster_name)
    end

    function wait_until_flushed()
        local prod = get_producer(1)
        for _ = 1, 50 do
            ngx.sleep(0.1)
            if prod.ringbuffer:left_num() == 0 and not prod.flushing then
                return
            end
        end
    end

    function reload_plugins()
        -- the reloaded plugin gets the producer that the old one has created
        local old_plugin = require("apisix.plugins.kafka-logger")
        local code, body = require("lib.test_admin").test('/apisix/admin/plugins/reload',
                                                          ngx.HTTP_PUT)
        assert(code < 300, body)
        ngx.sleep(1)
        assert(require("apisix.plugins.kafka-logger") ~= old_plugin, "not reloaded")
    end

    function hit(uri, times)
        local httpc = require("resty.http").new()
        for _ = 1, times do
            local res = assert(httpc:request_uri("http://127.0.0.1:1984" .. uri))
            assert(res.status == 200, res.status)
        end
    end
_EOC_

    $block->set_value("extra_init_by_lua", $extra_init_by_lua);
});

run_tests;

__DATA__

=== TEST 1: the limit covers the entries that the async producer has not sent yet
--- stream_conf_enable
--- extra_stream_config
    # a broker that accepts connections but never answers
    server {
        listen 1997;
        content_by_lua_block {
            ngx.sleep(60)
        }
    }
--- config
    location /t {
        content_by_lua_block {
            set_limit(3)
            set_route("/hello", 1997, {batch_max_size = 1})
            hit("/hello", 10)
            ngx.say("passed")
        }
    }
--- response_body
passed
--- error_log
max pending entries limit exceeded. discarding entry. total_pushed_entries: 3 total_processed_entries: 0 max_pending_entries: 3
--- timeout: 20



=== TEST 2: the entries leave the backlog once they are sent
--- config
    location /t {
        content_by_lua_block {
            set_limit(2)
            set_route("/hello", 9092, {batch_max_size = 1})

            for _ = 1, 3 do
                hit("/hello", 2)
                -- the producer also sends the messages of other plugins
                assert(get_producer(1):send("test2", nil, "message of another plugin"))
                wait_until_flushed()
            end
            ngx.say("passed")
        }
    }
--- response_body
passed
--- no_error_log
max pending entries limit exceeded
[error]
--- timeout: 20



=== TEST 3: the entries leave the backlog once the producer gives up on them
--- stream_conf_enable
--- extra_stream_config
    # a broker that closes every connection after a while
    server {
        listen 1997;
        content_by_lua_block {
            ngx.sleep(0.2)
        }
    }
--- config
    location /t {
        content_by_lua_block {
            set_limit(2)
            set_route("/hello", 1997, {batch_max_size = 1})
            for _ = 1, 3 do
                -- the producer holds two messages that are the same
                hit("/hello", 2)
                wait_until_flushed()
            end
            ngx.say("passed")
        }
    }
--- response_body
passed
--- error_log
buffered messages send to kafka err
--- no_error_log
max pending entries limit exceeded
--- timeout: 20



=== TEST 4: the producer does not wait for more messages when that would fill the backlog
--- config
    location /t {
        content_by_lua_block {
            set_limit(10)
            set_route("/hello", 9092, {batch_max_size = 10, producer_time_linger = 60})
            for _ = 1, 3 do
                -- a single message
                hit("/hello", 10)
                wait_until_flushed()
            end
            ngx.say("passed")
        }
    }
--- response_body
passed
--- no_error_log
max pending entries limit exceeded
[error]
--- timeout: 20



=== TEST 5: a flush goes on until it has sent all the batches
--- config
    location /t {
        content_by_lua_block {
            set_limit(1000)
            -- producer_batch_size makes the producer send the messages one by one
            set_route("/hello", 9092, {batch_max_size = 5, producer_batch_num = 5,
                                       producer_batch_size = 1, producer_time_linger = 60})
            hit("/hello", 15)
            ngx.sleep(0.1)

            local prod = get_producer(1)
            ngx.say("messages before the flush: ", prod.ringbuffer:left_num())
            prod:flush()
            wait_until_flushed()
            ngx.say("messages after the flush: ", prod.ringbuffer:left_num())
        }
    }
--- response_body
messages before the flush: 3
messages after the flush: 0
--- no_error_log
[error]
--- timeout: 20



=== TEST 6: a producer that fails holds on to its messages while there is room for more
--- config
    location /t {
        content_by_lua_block {
            set_limit(20)
            -- nothing listens on the port
            set_route("/hello", 1, {batch_max_size = 5, producer_batch_num = 5,
                                    producer_batch_size = 1, producer_time_linger = 60})
            local prod
            for i = 1, 5 do
                hit("/hello", 5)
                ngx.sleep(0.5)
                prod = prod or get_producer(1)
                ngx.say("messages after batch ", i, ": ", prod.ringbuffer:left_num())
            end
        }
    }
--- response_body
messages after batch 1: 1
messages after batch 2: 1
messages after batch 3: 2
messages after batch 4: 3
messages after batch 5: 3
--- error_log
buffered messages send to kafka err
--- no_error_log
max pending entries limit exceeded
--- timeout: 20



=== TEST 7: a producer without messages stays idle while another one is stuck
--- stream_conf_enable
--- extra_stream_config
    # a broker that accepts connections but never answers
    server {
        listen 1997;
        content_by_lua_block {
            ngx.sleep(60)
        }
    }
--- config
    location /t {
        content_by_lua_block {
            set_limit(3)
            set_route("/hello", 9092, {batch_max_size = 1, cluster_name = 1})
            set_route("/hello1", 1997, {batch_max_size = 1, cluster_name = 2})
            hit("/hello", 1)
            wait_until_flushed()

            -- a flush takes messages from the ring buffer until it is empty
            local ringbuffer = require("resty.kafka.ringbuffer")
            local pop = ringbuffer.pop
            local pops = 0
            ringbuffer.pop = function(...)
                pops = pops + 1
                return pop(...)
            end

            hit("/hello1", 3)
            ngx.sleep(2)
            ngx.say("flushed over and over: ", pops > 50)
        }
    }
--- response_body
flushed over and over: false
--- timeout: 20



=== TEST 8: a message that the producer rejects is not counted
--- config
    location /t {
        content_by_lua_block {
            set_limit(10)
            set_route("/hello", 9092, {batch_max_size = 1, producer_max_buffering = 1,
                                       producer_time_linger = 60})
            -- the first message stays in the ring buffer, which has no room for the others
            hit("/hello", 10)
            ngx.sleep(0.5)
            local prod = get_producer(1)
            ngx.say("messages: ", prod.ringbuffer:left_num())
            prod:flush()

            -- a single entry has to wait, as it is far from filling the backlog
            hit("/hello", 1)
            ngx.sleep(0.5)
            ngx.say("messages after the flush: ", prod.ringbuffer:left_num())
        }
    }
--- response_body
messages: 1
messages after the flush: 1
--- error_log
failed to send data to Kafka topic: buffer overflow
--- no_error_log
max pending entries limit exceeded
--- timeout: 20



=== TEST 9: the entries still leave the backlog after the plugins are reloaded
--- config
    location /t {
        content_by_lua_block {
            set_limit(2)
            set_route("/hello", 9092, {batch_max_size = 1})
            hit("/hello", 2)
            wait_until_flushed()

            reload_plugins()
            for _ = 1, 3 do
                hit("/hello", 2)
                wait_until_flushed()
            end
            ngx.say("passed")
        }
    }
--- response_body
passed
--- no_error_log
max pending entries limit exceeded
[error]
--- timeout: 20



=== TEST 10: the limit still covers the async producer after the plugins are reloaded
--- stream_conf_enable
--- extra_stream_config
    # a broker that accepts connections but never answers
    server {
        listen 1997;
        content_by_lua_block {
            ngx.sleep(60)
        }
    }
--- config
    location /t {
        content_by_lua_block {
            set_limit(3)
            set_route("/hello", 1997, {batch_max_size = 1})
            hit("/hello", 1)

            reload_plugins()
            hit("/hello", 10)
            ngx.say("passed")
        }
    }
--- response_body
passed
--- error_log
max pending entries limit exceeded. discarding entry. total_pushed_entries: 3 total_processed_entries: 0 max_pending_entries: 3
--- timeout: 20
