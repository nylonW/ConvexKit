import { ConvexError, v } from "convex/values";
import { query } from "./_generated/server";

export const whoami = query({
  args: {},
  returns: v.union(
    v.object({
      subject: v.string(),
      issuer: v.string(),
      tokenIdentifier: v.string(),
      name: v.optional(v.string()),
    }),
    v.null(),
  ),
  handler: async (ctx) => {
    const identity = await ctx.auth.getUserIdentity();
    if (!identity) {
      return null;
    }
    return {
      subject: identity.subject,
      issuer: identity.issuer,
      tokenIdentifier: identity.tokenIdentifier,
      name: identity.name,
    };
  },
});

export const requireAuth = query({
  args: {},
  returns: v.string(),
  handler: async (ctx) => {
    const identity = await ctx.auth.getUserIdentity();
    if (!identity) {
      throw new ConvexError({ code: "unauthenticated" });
    }
    return identity.subject;
  },
});
