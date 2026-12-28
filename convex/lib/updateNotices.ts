interface UpdateNoticePreferences {
  enabled: boolean;
  paperUpdated: boolean;
  backgroundSync: boolean;
  updateCooldownMinutes?: number;
}

const DEFAULT_COOLDOWN_MINUTES = 30;

/**
 * When to tell a user that a paper has changes. A negative interval means never; failed
 * automatic builds, which have a setting of their own, then repeat at the default interval.
 */
export function updateNoticeSettings(preferences: UpdateNoticePreferences): { enabled: boolean; cooldownMs: number } {
  const minutes = preferences.updateCooldownMinutes ?? DEFAULT_COOLDOWN_MINUTES;
  return {
    enabled: preferences.enabled && preferences.paperUpdated && preferences.backgroundSync && minutes >= 0,
    cooldownMs: (minutes < 0 ? DEFAULT_COOLDOWN_MINUTES : minutes) * 60 * 1000,
  };
}
