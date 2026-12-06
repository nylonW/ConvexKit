import { v } from "convex/values";
import { action, mutation, query } from "./_generated/server";

const everything = v.object({
  null: v.null(),
  int64: v.int64(),
  number: v.number(),
  boolean: v.boolean(),
  string: v.string(),
  bytes: v.bytes(),
  array: v.array(v.number()),
  object: v.object({ nested: v.string() }),
  record: v.record(v.string(), v.number()),
  optional: v.optional(v.string()),
  nullable: v.union(v.string(), v.null()),
  literal: v.literal("fixed"),
  status: v.union(v.literal("active"), v.literal("archived")),
  shape: v.union(
    v.object({ kind: v.literal("circle"), radius: v.number() }),
    v.object({ kind: v.literal("square"), side: v.number() }),
  ),
  anything: v.any(),
});

export const echo = query({
  args: { value: everything },
  returns: everything,
  handler: async (_ctx, { value }) => value,
});

export const echoAny = query({
  args: { value: v.any() },
  returns: v.any(),
  handler: async (_ctx, { value }) => value,
});

export const increment = mutation({
  args: { name: v.string(), by: v.int64() },
  returns: v.int64(),
  handler: async (ctx, { name, by }) => {
    const counter = await ctx.db
      .query("counters")
      .withIndex("by_name", (q) => q.eq("name", name))
      .unique();
    if (counter === null) {
      await ctx.db.insert("counters", { name, value: by });
      return by;
    }
    await ctx.db.patch(counter._id, { value: counter.value + by });
    return counter.value + by;
  },
});

export const greet = action({
  args: { name: v.string() },
  returns: v.string(),
  handler: async (_ctx, { name }) => `Hello, ${name}!`,
});

export const noArgs = query({
  args: {},
  returns: v.string(),
  handler: async () => "no arguments",
});

// Unions told apart by a boolean literal, or by a tag some variants lack,
// and number literals.
const tagged = v.object({
  level: v.union(v.literal(1), v.literal(2.5), v.literal(-1)),
  sent: v.union(
    v.object({ ok: v.literal(true) }),
    v.object({ ok: v.literal(false), message: v.string() }),
  ),
  result: v.union(
    v.object({
      ok: v.literal(false),
      error: v.object({ kind: v.literal("app_error"), message: v.string() }),
    }),
    v.object({ ok: v.literal(true), kind: v.literal("cancelled") }),
    v.object({ ok: v.literal(true), kind: v.literal("found"), name: v.string() }),
  ),
});

export const echoTagged = query({
  args: { contract: v.literal(2), value: tagged },
  returns: tagged,
  handler: async (_ctx, { value }) => value,
});
