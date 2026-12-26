class ProgressBarComponentPreview < ViewComponent::Preview
  # @display container_classes max-w-[400px] p-4
  # @param percent number
  # @param tone select ["neutral", "success", "warning", "destructive"]
  # @param role select ["progressbar", "meter"]
  def default(percent: 60, tone: "neutral", role: "progressbar")
    render DS::ProgressBar.new(
      percent: percent,
      tone: tone.to_sym,
      role: role,
      label: "Progress"
    )
  end
end
