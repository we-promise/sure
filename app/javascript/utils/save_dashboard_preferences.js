// Saves dashboard preferences in the background. The page already shows the
// choice, so a failed save is only logged.
export default async function saveDashboardPreferences(preferences) {
  const csrfToken = document.querySelector('meta[name="csrf-token"]');
  if (!csrfToken) {
    console.error("[Dashboard preferences] CSRF token not found.");
    return;
  }

  try {
    const response = await fetch("/dashboard/preferences", {
      method: "PATCH",
      headers: {
        "Content-Type": "application/json",
        "X-CSRF-Token": csrfToken.content,
      },
      body: JSON.stringify({ preferences }),
    });

    if (!response.ok) {
      console.error("[Dashboard preferences] Failed to save:", response.status);
    }
  } catch (error) {
    console.error("[Dashboard preferences] Network error saving:", error);
  }
}
