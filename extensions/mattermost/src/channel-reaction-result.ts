import { textResult } from "openclaw/plugin-sdk/tool-results";

export function toMattermostReactionResult({
  remove,
  emojiName,
  postId,
}: {
  remove: boolean;
  emojiName: string;
  postId: string;
}) {
  return textResult(
    remove
      ? `Removed reaction :${emojiName}: from ${postId}`
      : `Reacted with :${emojiName}: on ${postId}`,
    remove
      ? { ok: true, changed: true, removed: emojiName }
      : { ok: true, changed: true, added: emojiName },
  );
}
