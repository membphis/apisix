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
local core     = require("apisix.core")
local log_util = require("apisix.utils.log-util")
local producer = require ("resty.kafka.producer")
local ringbuffer_mod = require("resty.kafka.ringbuffer")
local sendbuffer_mod = require("resty.kafka.sendbuffer")
local bp_manager_mod = require("apisix.utils.batch-processor-manager")

local math     = math
local pairs    = pairs
local type     = type

local plugin_name = "kafka-logger"
local batch_processor_manager = bp_manager_mod.new("kafka logger", plugin_name)

local lrucache = core.lrucache.new({
    type = "plugin",
})

local schema = {
    type = "object",
    properties = {
        meta_format = {
            type = "string",
            default = "default",
            enum = {"default", "origin"},
        },
        log_format = {type = "object"},
        log_format_extra = {type = "object"},
        -- deprecated, use "brokers" instead
        broker_list = {
            type = "object",
            minProperties = 1,
            patternProperties = {
                [".*"] = {
                    description = "the port of kafka broker",
                    type = "integer",
                    minimum = 1,
                    maximum = 65535,
                },
            },
        },
        brokers = {
            type = "array",
            minItems = 1,
            items = {
                type = "object",
                properties = {
                    host = {
                        type = "string",
                        description = "the host of kafka broker",
                    },
                    port = {
                        type = "integer",
                        minimum = 1,
                        maximum = 65535,
                        description = "the port of kafka broker",
                    },
                    sasl_config = {
                        type = "object",
                        description = "sasl config",
                        properties = {
                            mechanism = {
                                type = "string",
                                default = "PLAIN",
                                enum = {"PLAIN", "SCRAM-SHA-256", "SCRAM-SHA-512"},
                            },
                            user = { type = "string", description = "user" },
                            password =  { type = "string", description = "password" },
                        },
                        required = {"user", "password"},
                    },
                },
                required = {"host", "port"},
            },
            uniqueItems = true,
        },
        tls = {
            type = "object",
            description = "tls config for connecting to kafka brokers",
            properties = {
                verify = {
                    type = "boolean",
                    default = false,
                },
            },
        },
        kafka_topic = {type = "string"},
        producer_type = {
            type = "string",
            default = "async",
            enum = {"async", "sync"},
        },
        required_acks = {
            type = "integer",
            default = 1,
            enum = { 1, -1 },
        },
        key = {type = "string"},
        timeout = {type = "integer", minimum = 1, default = 3},
        include_req_body = {type = "boolean", default = false},
        include_req_body_expr = {
            type = "array",
            minItems = 1,
            items = {
                type = "array"
            }
        },
        include_resp_body = {type = "boolean", default = false},
        include_resp_body_expr = {
            type = "array",
            minItems = 1,
            items = {
                type = "array"
            }
        },
        max_req_body_bytes = {type = "integer", minimum = 1, default = 524288},
        max_resp_body_bytes = {type = "integer", minimum = 1, default = 524288},
        -- in lua-resty-kafka, cluster_name is defined as number
        -- see https://github.com/doujiang24/lua-resty-kafka#new-1
        cluster_name = {type = "integer", minimum = 1, default = 1},
        -- config for lua-resty-kafka, default value is same as lua-resty-kafka
        producer_batch_num = {type = "integer", minimum = 1, default = 200},
        producer_batch_size = {type = "integer", minimum = 0, default = 1048576},
        producer_max_buffering = {type = "integer", minimum = 1, default = 50000},
        producer_time_linger = {type = "integer", minimum = 1, default = 1},
        meta_refresh_interval = {type = "integer", minimum = 1, default = 30},
        -- send message with the Produce API version, only version 2 carries
        -- the message timestamp, so that brokers can store it
        api_version = {
            type = "integer",
            default = 1,
            enum = {0, 1, 2},
        },
    },
    oneOf = {
        { required = {"broker_list", "kafka_topic"},},
        { required = {"brokers", "kafka_topic"},},
    },
    encrypt_fields = {"brokers.sasl_config.password"},
}

local metadata_schema = {
    type = "object",
    properties = {
        log_format_extra = {
            type = "object"
        },
        log_format = {
            type = "object"
        },
    },
}

local _M = {
    version = 0.1,
    priority = 403,
    name = plugin_name,
    schema = batch_processor_manager:wrap_schema(schema),
    metadata_schema = batch_processor_manager:wrap_metadata_schema(metadata_schema),
}


function _M.check_schema(conf, schema_type)
    if schema_type == core.schema.TYPE_METADATA then
        return core.schema.check(metadata_schema, conf)
    end

    local ok, err = core.schema.check(schema, conf)
    if not ok then
        return nil, err
    end

    core.utils.check_tls_bool({"tls.verify"}, conf, plugin_name)
    return log_util.check_log_schema(conf)
end


local function get_partition_id(prod, topic, log_message)
    if prod.async then
        local ringbuffer = prod.ringbuffer
        for i = 1, ringbuffer.size, 3 do
            if ringbuffer.queue[i] == topic and
                ringbuffer.queue[i+2] == log_message then
                return math.floor(i / 3)
            end
        end
        core.log.info("current topic in ringbuffer has no message")
        return nil
    end

    -- sync mode
    local sendbuffer = prod.sendbuffer
    if not sendbuffer.topics[topic] then
        core.log.info("current topic in sendbuffer has no message")
        return nil
    end
    for i, message in pairs(sendbuffer.topics[topic]) do
        if log_message == message.queue[2] then
            return i
        end
    end
end


local function count_unsent_entries(unsent, manager, num)
    unsent.entries_num = unsent.entries_num + num

    local entries_num = (unsent.managers[manager] or 0) + num
    -- a manager without entries is dropped, so that an old copy of the plugin can go away
    unsent.managers[manager] = entries_num > 0 and entries_num or nil
end


local function add_unsent_message(unsent, message, entries_num)
    -- the producer can hold several messages that are the same
    local records = unsent.messages[message]
    if not records then
        records = {}
        unsent.messages[message] = records
    end

    core.table.insert(records, {manager = batch_processor_manager, entries_num = entries_num})
    batch_processor_manager:add_unsent_entries(entries_num)
end


local function remove_unsent_message(unsent, message)
    local records = unsent.messages[message]
    if not records then
        -- sent by another plugin, which shares the producer of the same cluster_name
        return
    end

    local record = core.table.remove(records)
    if #records == 0 then
        unsent.messages[message] = nil
    end

    count_unsent_entries(unsent, record.manager, -record.entries_num)
    record.manager:add_unsent_entries(-record.entries_num)
end


-- send() of an async producer returns as soon as the message is in the ring buffer. The
-- producer only calls back for the messages it fails to send, so hook the methods that
-- every message goes through to keep its entries pending until it has left the producer.
--
-- Every conf with the same cluster_name gets the same async producer. It also outlives this
-- module: after the plugins are reloaded, the new copy of the module gets it too, while the
-- requests that started before still log through the old copy, which has a batch processor
-- manager of its own. So the producer is hooked only once, all the copies share the state
-- that is kept in it, and each message remembers the manager that counts its entries.
local function track_unsent_messages(prod)
    if prod.unsent then
        return
    end

    local unsent = {
        entries_num = 0,
        -- [manager] = its part of entries_num
        managers = {},
        -- [message] = {{manager = ..., entries_num = ...}, ...}
        messages = {},
    }
    prod.unsent = unsent

    -- whether a flush has just finished, whether the brokers accepted any of its messages,
    -- and whether the last flush failed, which means that they accepted none
    local flushed, accepted, failing = false, false, false

    prod.sendbuffer.offset = function(self, topic, partition_id, offset)
        if offset then
            accepted = true
        end
        return sendbuffer_mod.offset(self, topic, partition_id, offset)
    end

    -- clears a partition once its messages are sent, or once the producer gives up on them
    prod.sendbuffer.clear = function(self, topic, partition_id)
        local buffer = self.topics[topic][partition_id]
        for i = 2, buffer.index, 2 do
            remove_unsent_message(unsent, buffer.queue[i])
        end
        flushed = true
        return sendbuffer_mod.clear(self, topic, partition_id)
    end

    -- Decides, after a message is added and at the end of each flush, whether to flush
    -- (again) or to leave the messages to the next producer_time_linger tick. By itself
    -- the producer only compares the number of messages with producer_batch_num. But a
    -- message holds up to batch_max_size entries, and producer_batch_size can end a flush
    -- after a single one, so the few messages left could fill the backlog although the
    -- brokers keep up.
    prod.ringbuffer.need_send = function(self)
        local sent = flushed and accepted
        if flushed then
            failing = not accepted
            flushed, accepted = false, false
        end

        -- never flush an empty buffer, that would go on forever
        if self.num == 0 then
            return false
        end

        if ringbuffer_mod.need_send(self) then
            return true
        end

        -- the last flush went well, and did not take all the batches
        if sent and unsent.entries_num >= self.batch_num then
            return true
        end

        -- Do not wait once the entries take up as much room as there is left. But a flush
        -- that fails loses its messages, so if the last one did, hold on to them until
        -- there is no room at all.
        for manager, entries_num in pairs(unsent.managers) do
            if not manager:has_room_for(failing and 0 or entries_num) then
                return true
            end
        end
        return false
    end
end


local function create_producer(broker_list, broker_config, cluster_name)
    core.log.info("create new kafka producer instance")
    local prod, err = producer:new(broker_list, broker_config, cluster_name)
    if prod and prod.async then
        track_unsent_messages(prod)
    end
    return prod, err
end


local function send_kafka_data(conf, log_message, entries_num, prod)
    -- nil for a sync producer
    local unsent = prod.unsent
    if unsent then
        -- send() already decides whether to flush. The manager does not need to know yet:
        -- to it, the entries stay pending with their batch until this function returns.
        count_unsent_entries(unsent, batch_processor_manager, entries_num)
    end

    local ok, err = prod:send(conf.kafka_topic, conf.key, log_message)
    core.log.info("partition_id: ",
                  core.log.delay_exec(get_partition_id,
                                      prod, conf.kafka_topic, log_message))

    if not ok then
        if unsent then
            count_unsent_entries(unsent, batch_processor_manager, -entries_num)
        end
        return false, "failed to send data to Kafka topic: " .. err ..
                ", brokers: " .. core.json.encode(conf.broker_list)
    end

    if unsent then
        add_unsent_message(unsent, log_message, entries_num)
    end

    return true
end


_M.access = log_util.check_and_read_req_body


function _M.body_filter(conf, ctx)
    log_util.collect_body(conf, ctx)
end


function _M.log(conf, ctx)
    local entry
    if conf.meta_format == "origin" then
        entry = log_util.get_req_original(ctx, conf)
        -- core.log.info("origin entry: ", entry)

    else
        entry = log_util.get_log_entry(plugin_name, conf, ctx)
    end

    if batch_processor_manager:add_entry(conf, entry) then
        return
    end

    -- reuse producer via lrucache to avoid unbalanced partitions of messages in kafka
    local broker_list = core.table.clone(conf.brokers or {})
    local broker_config = {}

    if conf.broker_list then
        for host, port in pairs(conf.broker_list) do
            local broker = {
                host = host,
                port = port
            }
            core.table.insert(broker_list, broker)
        end
    end

    broker_config["request_timeout"] = conf.timeout * 1000
    broker_config["producer_type"] = conf.producer_type
    broker_config["required_acks"] = conf.required_acks
    broker_config["batch_num"] = conf.producer_batch_num
    broker_config["batch_size"] = conf.producer_batch_size
    broker_config["max_buffering"] = conf.producer_max_buffering
    broker_config["flush_time"] = conf.producer_time_linger * 1000
    broker_config["refresh_interval"] = conf.meta_refresh_interval * 1000
    broker_config["api_version"] = conf.api_version
    if conf.tls then
        broker_config["ssl"] = true
        broker_config["ssl_verify"] = conf.tls.verify
    end

    local prod, err = core.lrucache.plugin_ctx(lrucache, ctx, nil, create_producer,
                                               broker_list, broker_config, conf.cluster_name)
    core.log.info("kafka cluster name ", conf.cluster_name, ", broker_list[1] port ",
                  prod.client.broker_list[1].port)
    if err then
        return nil, "failed to identify the broker specified: " .. err
    end

    -- Generate a function to be executed by the batch processor
    local func = function(entries, batch_max_size)
        local data, err
        if batch_max_size == 1 then
            data = entries[1]
            if type(data) ~= "string" then
                data, err = core.json.encode(data) -- encode as single {}
            end
        else
            data, err = core.json.encode(entries) -- encode as array [{}]
        end

        if not data then
            return false, 'error occurred while encoding the data: ' .. err
        end

        return send_kafka_data(conf, data, #entries, prod)
    end

    batch_processor_manager:add_entry_to_new_processor(conf, entry, ctx, func)
end


return _M
