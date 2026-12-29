module Settings::HostingCredentialsHelper
  # A password manager may populate several provider keys on page load.
  # Submit credentials only when the operator explicitly saves this form.
  def hosting_credentials_form(locked: false, &block)
    styled_form_with model: Setting.new, url: settings_hosting_path, method: :patch,
                     class: "space-y-3", autocomplete: "off",
                     data: {
                       controller: "hosting-credentials",
                       action: "turbo:submit-start@document->hosting-credentials#trackSubmission " \
                               "turbo:before-morph-element->hosting-credentials#preserveDraft " \
                               "turbo:render@document->hosting-credentials#reset"
                     } do |form|
      fields = capture(form, &block)
      locked ? fields : safe_join([ fields, form.submit(t("settings.hostings.save_credentials")) ])
    end
  end
end
