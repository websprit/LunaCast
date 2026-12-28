// Meeting-specific policy. The generic transport SDK does not decide where
// a portal-issued bearer token or an invitation may be sent.
const loopback = host => ["localhost", "127.0.0.1", "[::1]"].includes(host);
const hash = /^[a-f0-9]{64}$/;

export function cleanMeetingUrl(href) {
  const url = new URL(href);
  url.hash = "";
  const allowed = ["room", "uid", "mode", "vmode", "codec"];
  for (const field of [...url.searchParams.keys()]) {
    if (!allowed.includes(field)) url.searchParams.delete(field);
  }
  return url;
}

export function meetingConfig(data, href) {
  const page = new URL(href);
  // Pin the whole portal to the landing page's directory, including on a
  // shared host where the origin's root paths belong to another application.
  const prefix = new URL(".", page).pathname.slice(0, -1);
  const dev = data.development === true;
  const localHttp = dev && page.protocol === "http:" && loopback(page.hostname);
  if (typeof data.development !== "boolean" || (!localHttp && page.protocol !== "https:") ||
      !/^(?:\/[A-Za-z0-9_-]+)*$/.test(prefix) || data.adminUrl !== page.origin + prefix ||
      (!dev && data.requiresAccessCode !== true)) {
    throw new Error("Invalid meeting portal configuration.");
  }
  const wt = new URL(data.wtUrl);
  const ws = new URL(data.wsUrl);
  if (data.wtUrl !== "https://" + wt.host + "/moq" ||
      data.wsUrl !== (localHttp ? "ws://" : "wss://") + ws.host + prefix + "/ws" ||
      (localHttp && !loopback(ws.hostname)) ||
      (!dev && (wt.host !== page.hostname + ":4433" || ws.host !== page.host)) ||
      (data.certSha256 && !hash.test(data.certSha256))) {
    throw new Error("Invalid meeting endpoint. Check the portal configuration.");
  }
  return Object.freeze({
    development: dev, wtUrl: data.wtUrl, wsUrl: data.wsUrl, adminUrl: data.adminUrl,
    certSha256: data.certSha256 || "", requiresAccessCode: Boolean(data.requiresAccessCode),
    defaultRoom: dev ? data.defaultRoom : "",
  });
}

export function validateTicketTargets(config, candidate) {
  for (const field of ["wtUrl", "adminUrl", "wsUrl", "certSha256"]) {
    if (field in candidate && candidate[field] !== config[field]) {
      throw new Error("Meeting endpoint changed. Reload and sign in again.");
    }
  }
}

export function meetingRequest(config, {room, uid, accessCode}, maxBitrateBps, identityToken) {
  const payload = {room, uid, accessCode};
  if (config.development) {
    payload.maxBitrateBps = maxBitrateBps;
    if (identityToken) payload.identityToken = identityToken;
  }
  return payload;
}

export async function checkTicket(config, ticket, {room, uid}, key, previous = null) {
  validateTicketTargets(config, ticket);
  const {token, canPublish, requireE2ee, expiresIn, keySha256} = ticket;
  if (typeof token !== "string" || !token || ticket.room !== room || ticket.uid !== uid) {
    throw new Error("Unexpected meeting or participant in authorization response.");
  }
  if (config.development) {
    return {canPublish: true, requireE2ee: false, expiresIn: 0};
  }
  if (typeof canPublish !== "boolean" || typeof requireE2ee !== "boolean" ||
      !Number.isInteger(expiresIn) || expiresIn < 50 || expiresIn > 600 ||
      (previous && (previous.canPublish !== canPublish || previous.requireE2ee !== requireE2ee ||
                    previous.keySha256 !== keySha256))) {
    throw new Error("Meeting authorization changed or expired. Ask for a new invitation.");
  }
  if (requireE2ee) {
    if (!hash.test(key) || !hash.test(keySha256)) {
      throw new Error("This meeting requires the 64-character media key from your organizer.");
    }
    const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(key));
    const hex = Array.from(new Uint8Array(bytes), b => b.toString(16).padStart(2, "0")).join("");
    if (hex !== keySha256) throw new Error("Incorrect media key. Check with your organizer.");
  } else if (key || keySha256 !== null) {
    throw new Error("This meeting uses transport encryption only. Confirm the meeting with your organizer.");
  }
  return Object.freeze({canPublish, requireE2ee, expiresIn, keySha256});
}

// Leave sufficient time for the next authorization, including a short last
// ticket near the scheduled meeting end. Never extend an expired session.
export function renewalDelay(expiresIn, elapsedMs) {
  return Math.max(0, Math.floor((expiresIn - Math.min(60, expiresIn / 3)) * 1000 - elapsedMs));
}
