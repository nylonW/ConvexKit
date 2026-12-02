import { paginationOptsValidator } from "convex/server";
import { ConvexError, v } from "convex/values";
import { mutation, query } from "./_generated/server";

const message = v.object({
  _id: v.id("messages"),
  _creationTime: v.number(),
  channel: v.string(),
  body: v.string(),
  author: v.optional(v.string()),
});

export const list = query({
  args: { channel: v.string() },
  returns: v.array(message),
  handler: async (ctx, { channel }) => {
    return await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .collect();
  },
});

export const count = query({
  args: { channel: v.string() },
  returns: v.number(),
  handler: async (ctx, { channel }) => {
    const messages = await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .collect();
    return messages.length;
  },
});

// With an author, only that author's messages.
export const page = query({
  args: {
    channel: v.string(),
    author: v.optional(v.string()),
    paginationOpts: paginationOptsValidator,
  },
  handler: async (ctx, { channel, author, paginationOpts }) => {
    const messages = ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel));
    return await (
      author === undefined
        ? messages
        : messages.filter((q) => q.eq(q.field("author"), author))
    )
      .order("desc")
      .paginate(paginationOpts);
  },
});

// Fails for the halves of a page the client is splitting, which are the
// only pages asked for with an end cursor.
export const unsplittablePage = query({
  args: { channel: v.string(), paginationOpts: paginationOptsValidator },
  handler: async (ctx, { channel, paginationOpts }) => {
    if (paginationOpts.endCursor != null) {
      throw new Error("this page can't be split");
    }
    return await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .order("desc")
      .paginate(paginationOpts);
  },
});

// The same, with a validator for what it returns, so the code generator
// knows the type of the items.
export const typedPage = query({
  args: { channel: v.string(), paginationOpts: paginationOptsValidator },
  returns: v.object({
    page: v.array(message),
    isDone: v.boolean(),
    continueCursor: v.string(),
    splitCursor: v.optional(v.union(v.string(), v.null())),
    pageStatus: v.optional(
      v.union(
        v.literal("SplitRecommended"),
        v.literal("SplitRequired"),
        v.null(),
      ),
    ),
  }),
  handler: async (ctx, { channel, paginationOpts }) => {
    return await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .order("desc")
      .paginate(paginationOpts);
  },
});

export const send = mutation({
  args: {
    channel: v.string(),
    body: v.string(),
    author: v.optional(v.string()),
  },
  returns: v.id("messages"),
  handler: async (ctx, args) => {
    return await ctx.db.insert("messages", args);
  },
});

export const sendMany = mutation({
  args: { channel: v.string(), bodies: v.array(v.string()) },
  returns: v.null(),
  handler: async (ctx, { channel, bodies }) => {
    for (const body of bodies) {
      await ctx.db.insert("messages", { channel, body });
    }
    return null;
  },
});

export const remove = mutation({
  args: { id: v.id("messages") },
  returns: v.null(),
  handler: async (ctx, { id }) => {
    await ctx.db.delete(id);
    return null;
  },
});

// Always fails, with data for the client.
export const sendForbidden = mutation({
  args: { channel: v.string(), body: v.string() },
  returns: v.null(),
  handler: async (_ctx, { channel }) => {
    throw new ConvexError({ code: "forbidden", channel });
  },
});

// Always fails, without data.
export const sendBroken = mutation({
  args: { channel: v.string(), body: v.string() },
  returns: v.null(),
  handler: async () => {
    throw new Error("this mutation is broken");
  },
});

// Paginated query that accepts an optional `streamArgs` and returns extra
// sibling fields (`streams`) alongside `{ page, isDone, continueCursor }`.
export const pageWithStreams = query({
  args: {
    channel: v.string(),
    author: v.optional(v.string()),
    streamArgs: v.optional(v.object({ kind: v.string() })),
    paginationOpts: paginationOptsValidator,
  },
  handler: async (ctx, { channel, author, streamArgs, paginationOpts }) => {
    const messages = ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel));
    const page = await (
      author === undefined
        ? messages
        : messages.filter((q) => q.eq(q.field("author"), author))
    )
      .order("desc")
      .paginate(paginationOpts);
    return {
      ...page,
      streams: {
        kind: streamArgs?.kind ?? "none",
        tag: "preserved-sibling",
      },
    };
  },
});

export const failIfEmpty = query({
  args: { channel: v.string() },
  returns: v.number(),
  handler: async (ctx, { channel }) => {
    const messages = await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .collect();
    if (messages.length === 0) {
      throw new ConvexError({ code: "empty", channel });
    }
    return messages.length;
  },
});

export const failIfEmptyPage = query({
  args: { channel: v.string(), paginationOpts: paginationOptsValidator },
  handler: async (ctx, { channel, paginationOpts }) => {
    const existing = await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .first();
    if (!existing) {
      throw new ConvexError({ code: "empty", channel });
    }
    return await ctx.db
      .query("messages")
      .withIndex("by_channel", (q) => q.eq("channel", channel))
      .order("desc")
      .paginate(paginationOpts);
  },
});
