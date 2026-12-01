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
});
