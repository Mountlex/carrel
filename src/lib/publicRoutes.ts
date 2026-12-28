/** Pages anyone can open without signing in: shared papers and the privacy policy. */
export function isPublicRoute(pathname: string): boolean {
  return /^\/(privacy|share\/[^/]+)\/?$/.test(pathname);
}
