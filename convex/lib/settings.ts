export function resolveBackgroundRefreshEnabled(options: {
  repoSetting?: boolean | null;
  userDefault?: boolean | null;
}): boolean {
  if (options.repoSetting === true) return true;
  if (options.repoSetting === false) return false;
  return options.userDefault ?? true;
}
