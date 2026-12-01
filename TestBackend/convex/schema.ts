import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";

export default defineSchema({
  messages: defineTable({
    channel: v.string(),
    body: v.string(),
    author: v.optional(v.string()),
  }).index("by_channel", ["channel"]),
  counters: defineTable({
    name: v.string(),
    value: v.int64(),
  }).index("by_name", ["name"]),
  agentMessages: defineTable({
    threadId: v.string(),
    order: v.number(),
    stepOrder: v.number(),
    role: v.string(),
    status: v.string(),
    text: v.string(),
    parts: v.array(v.any()),
    agentName: v.optional(v.string()),
  }).index("by_thread_order", ["threadId", "order", "stepOrder"]),
  agentStreams: defineTable({
    threadId: v.string(),
    streamId: v.string(),
    order: v.number(),
    stepOrder: v.number(),
    status: v.string(),
    agentName: v.optional(v.string()),
    format: v.optional(v.string()),
  })
    .index("by_thread", ["threadId", "order"])
    .index("by_streamId", ["streamId"]),
  agentDeltas: defineTable({
    streamId: v.string(),
    start: v.number(),
    end: v.number(),
    parts: v.array(v.any()),
  }).index("by_stream_start", ["streamId", "start"]),
});
