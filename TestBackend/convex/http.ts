import { httpRouter } from "convex/server";
import { httpAction } from "./_generated/server";

const http = httpRouter();

http.route({
  path: "/echo",
  method: "POST",
  handler: httpAction(async (_ctx, request) => {
    const body = await request.text();
    const customHeader = request.headers.get("X-Test-Header") ?? "";
    return new Response(
      JSON.stringify({
        method: request.method,
        body,
        header: customHeader,
        length: body.length,
      }),
      {
        status: 200,
        headers: { "Content-Type": "application/json" },
      },
    );
  }),
});

http.route({
  path: "/upload-echo",
  method: "PUT",
  handler: httpAction(async (_ctx, request) => {
    const bytes = new Uint8Array(await request.arrayBuffer());
    return new Response(
      JSON.stringify({
        byteCount: bytes.byteLength,
        contentType: request.headers.get("Content-Type") ?? "",
      }),
      {
        status: 200,
        headers: { "Content-Type": "application/json" },
      },
    );
  }),
});

http.route({
  path: "/fail",
  method: "GET",
  handler: httpAction(async () => {
    return new Response("intentional failure", { status: 418 });
  }),
});

export default http;
