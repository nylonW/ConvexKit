import { paginationOptsValidator } from "convex/server";
import { v } from "convex/values";
import { mutation, query } from "./_generated/server";

const streamArgsValidator = v.optional(
  v.union(
    v.object({
      kind: v.literal("list"),
      startOrder: v.number(),
    }),
    v.object({
      kind: v.literal("deltas"),
      cursors: v.array(
        v.object({
          streamId: v.string(),
          cursor: v.number(),
        }),
      ),
    }),
  ),
);

export const listMessages = query({
  args: {
    threadId: v.string(),
    paginationOpts: paginationOptsValidator,
    streamArgs: streamArgsValidator,
  },
  handler: async (ctx, { threadId, paginationOpts, streamArgs }) => {
    if (streamArgs?.kind === "list") {
      const streams = await ctx.db
        .query("agentStreams")
        .withIndex("by_thread", (q) =>
          q.eq("threadId", threadId).gte("order", streamArgs.startOrder),
        )
        .collect();
      const active = streams
        .filter((s) => s.status === "streaming")
        .map((s) => ({
          streamId: s.streamId,
          order: s.order,
          stepOrder: s.stepOrder,
          status: s.status,
          agentName: s.agentName,
          format: s.format ?? "UIMessageChunk",
        }));
      return {
        page: [],
        isDone: true,
        continueCursor: "",
        streams: {
          kind: "list",
          messages: active,
        },
      };
    }

    if (streamArgs?.kind === "deltas") {
      const deltas = [];
      for (const { streamId, cursor } of streamArgs.cursors) {
        const rows = await ctx.db
          .query("agentDeltas")
          .withIndex("by_stream_start", (q) => q.eq("streamId", streamId))
          .collect();
        for (const row of rows) {
          if (row.end > cursor) {
            deltas.push({
              streamId: row.streamId,
              start: row.start,
              end: row.end,
              parts: row.parts,
            });
          }
        }
      }
      return {
        page: [],
        isDone: true,
        continueCursor: "",
        streams: {
          kind: "deltas",
          deltas,
        },
      };
    }

    const result = await ctx.db
      .query("agentMessages")
      .withIndex("by_thread_order", (q) => q.eq("threadId", threadId))
      .order("desc")
      .paginate(paginationOpts);

    return {
      ...result,
      page: result.page.map((m) => ({
        id: m._id,
        key: `${threadId}-${m.order}-${m.stepOrder}`,
        order: m.order,
        stepOrder: m.stepOrder,
        role: m.role,
        status: m.status,
        text: m.text,
        parts: m.parts,
        agentName: m.agentName,
        _creationTime: m._creationTime,
      })),
    };
  },
});

export const sendMessage = mutation({
  args: {
    threadId: v.string(),
    prompt: v.string(),
  },
  returns: v.number(),
  handler: async (ctx, { threadId, prompt }) => {
    const existing = await ctx.db
      .query("agentMessages")
      .withIndex("by_thread_order", (q) => q.eq("threadId", threadId))
      .order("desc")
      .first();
    const order = existing ? existing.order + 1 : 0;
    await ctx.db.insert("agentMessages", {
      threadId,
      order,
      stepOrder: 0,
      role: "user",
      status: "success",
      text: prompt,
      parts: [{ type: "text", text: prompt }],
    });
    return order;
  },
});

export const startStream = mutation({
  args: {
    threadId: v.string(),
    streamId: v.string(),
    order: v.number(),
    stepOrder: v.optional(v.number()),
    agentName: v.optional(v.string()),
  },
  returns: v.null(),
  handler: async (ctx, { threadId, streamId, order, stepOrder, agentName }) => {
    await ctx.db.insert("agentStreams", {
      threadId,
      streamId,
      order,
      stepOrder: stepOrder ?? 0,
      status: "streaming",
      agentName,
      format: "UIMessageChunk",
    });
    return null;
  },
});

export const appendDelta = mutation({
  args: {
    streamId: v.string(),
    start: v.number(),
    end: v.number(),
    parts: v.array(v.any()),
  },
  returns: v.null(),
  handler: async (ctx, args) => {
    await ctx.db.insert("agentDeltas", args);
    return null;
  },
});

export const finishStream = mutation({
  args: {
    threadId: v.string(),
    streamId: v.string(),
    order: v.number(),
    stepOrder: v.optional(v.number()),
    text: v.string(),
    parts: v.array(v.any()),
    agentName: v.optional(v.string()),
  },
  returns: v.null(),
  handler: async (ctx, { threadId, streamId, order, stepOrder, text, parts, agentName }) => {
    const stream = await ctx.db
      .query("agentStreams")
      .withIndex("by_streamId", (q) => q.eq("streamId", streamId))
      .first();
    if (stream) {
      await ctx.db.patch(stream._id, { status: "finished" });
    }
    await ctx.db.insert("agentMessages", {
      threadId,
      order,
      stepOrder: stepOrder ?? 0,
      role: "assistant",
      status: "success",
      text,
      parts,
      agentName,
    });
    return null;
  },
});

export const insertMessage = mutation({
  args: {
    threadId: v.string(),
    order: v.number(),
    stepOrder: v.optional(v.number()),
    role: v.string(),
    text: v.string(),
    agentName: v.optional(v.string()),
  },
  returns: v.null(),
  handler: async (ctx, { threadId, order, stepOrder, role, text, agentName }) => {
    await ctx.db.insert("agentMessages", {
      threadId,
      order,
      stepOrder: stepOrder ?? 0,
      role,
      status: "success",
      text,
      parts: [{ type: "text", text }],
      agentName,
    });
    return null;
  },
});
