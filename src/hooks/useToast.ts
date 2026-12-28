import { useState, useCallback } from "react";
import { getErrorMessage } from "../lib/errors";

export type ToastType = "error" | "success" | "info";

export interface ToastState {
  message: string;
  type: ToastType;
}

/**
 * Hook for managing toast notifications with standardized error handling.
 *
 * @example
 * const { toast, showToast, showError, showSuccess, clearToast } = useToast();
 *
 * // Show error from catch block
 * try {
 *   await someAction();
 * } catch (error) {
 *   showError(error);
 * }
 *
 * // Show success message
 * showSuccess("Repository added successfully");
 *
 * // In JSX
 * {toast && <Toast message={toast.message} type={toast.type} onClose={clearToast} />}
 */
export function useToast() {
  const [toast, setToast] = useState<ToastState | null>(null);

  const showToast = useCallback((message: string, type: ToastType = "info") => {
    setToast({ message, type });
  }, []);

  const showError = useCallback((error: unknown, fallbackMessage = "An error occurred") => {
    setToast({ message: getErrorMessage(error, fallbackMessage), type: "error" });
  }, []);

  const showSuccess = useCallback((message: string) => {
    setToast({ message, type: "success" });
  }, []);

  const clearToast = useCallback(() => {
    setToast(null);
  }, []);

  return {
    toast,
    showToast,
    showError,
    showSuccess,
    clearToast,
  };
}
