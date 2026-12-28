import { describe, expect, it } from "vitest";
import { isPublicRoute } from "./publicRoutes";

describe("pages open to signed-out visitors", () => {
  it.each(["/privacy", "/privacy/", "/share/online-scheduling-x1y2", "/share/online-scheduling-x1y2/"])(
    "shows %s without signing in", (path) => expect(isPublicRoute(path)).toBe(true));

  it.each(["/", "/repositories", "/profile", "/papers/abc", "/share", "/share/", "/share/a/b", "/privacy-settings", "/papers/share/a"])(
    "keeps %s behind sign-in", (path) => expect(isPublicRoute(path)).toBe(false));
});
