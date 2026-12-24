/** Prüft, ob das Token laut Claim des Custom Access Token Hooks freigeschaltet ist */
export function isApprovedPayload(payload) {
  return payload?.app_metadata?.is_approved === true;
}
