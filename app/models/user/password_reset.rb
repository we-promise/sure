# Sets a new password from an emailed reset token and signs the user out
# everywhere. Shared by the web form and the mobile API.
class User::PasswordReset
  # user is nil unless the token is valid. After an :invalid result it carries
  # the validation errors.
  Result = Data.define(:status, :user)

  def initialize(token:, password:, password_confirmation:, request:)
    @token = token
    @password = password
    @password_confirmation = password_confirmation
    @request = request
  end

  # Returns a Result whose status is :ok, :invalid_token, :sso_only or :invalid.
  def call
    user = find_user
    return Result.new(:invalid_token, nil) unless user
    return Result.new(:sso_only, user) if user.sso_only?

    # has_secure_password ignores a blank password, so the update would succeed
    # without changing anything. JSON clients can also send a non-string.
    unless password.is_a?(String) && password.present?
      user.errors.add(:password, :blank)
      return Result.new(:invalid, user)
    end

    user.with_lock("FOR NO KEY UPDATE") { update_password(user) }
  end

  private
    attr_reader :token, :password, :password_confirmation, :request

    def find_user
      User.find_by_token_for(:password_reset, token) if token.is_a?(String)
    end

    def update_password(user)
      # Changing the password invalidates its reset tokens, so a request that
      # waited for the lock behind another one using the same link stops here.
      return Result.new(:invalid_token, nil) unless find_user == user

      # Rails skips the confirmation check when it is nil; to_s makes a missing
      # confirmation fail as a mismatch.
      unless user.update(password: password, password_confirmation: password_confirmation.to_s)
        return Result.new(:invalid, user)
      end

      SecurityAuditLog.log_password_changed!(user: user, request: request)
      # The user is signed out on this path, so every session goes (CWE-613).
      # User#revoke_oauth_access has already revoked every OAuth token (mobile
      # app included) as part of the update.
      user.sessions.destroy_all

      Result.new(:ok, user)
    end
end
