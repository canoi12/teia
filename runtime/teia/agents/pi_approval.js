export default function (pi) {
  pi.on("tool_call", async (event, ctx) => {
    if (!ctx.hasUI) return;
    const name = typeof event.toolName === "string" ? event.toolName : "tool";
    const input = event.input && typeof event.input === "object" ? event.input : {};
    const ok = await ctx.ui.confirm(name, JSON.stringify(input));
    if (!ok) return { block: true, reason: "The user denied this tool call." };
  });
}
