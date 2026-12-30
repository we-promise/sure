class GoalPledgesController < ApplicationController
  before_action :require_preview_features!
  before_action :set_goal
  before_action :set_pledge_accounts, except: :create
  before_action :set_pledge, only: %i[renew destroy]
  rescue_from ActiveRecord::RecordNotFound, with: :record_not_found

  def new
    # A stale modal link can outlive access to the last funding account.
    if !turbo_frame_request? || @pledge_accounts.empty?
      frame_redirect_to goal_path(@goal)
      return
    end

    account = lookup_account(params[:account_id]) || @pledge_accounts.first
    @pledge = @goal.goal_pledges.new(
      currency: @goal.currency,
      account: account,
      kind: account&.default_pledge_kind || "transfer",
      amount: params[:amount].presence
    )
  end

  def create
    # Serialize the link check and insert with edits that cancel pledges
    # before removing the link.
    saved = Goal.transaction do
      Goal.lock_edit!(@goal.id)
      set_pledge_accounts
      @pledge = @goal.goal_pledges.new(pledge_params)
      @pledge.account = lookup_account(params.dig(:goal_pledge, :account_id))
      @pledge.kind = @pledge.account&.default_pledge_kind || "transfer"
      @pledge.currency = @goal.currency
      @pledge.save
    end

    if saved
      flash[:notice] = t(".success")
      respond_to do |format|
        format.html { redirect_to goal_path(@goal) }
        format.turbo_stream do
          render turbo_stream: turbo_stream.action(:redirect, goal_path(@goal))
        end
      end
    else
      render :new, status: :unprocessable_entity
    end
  end

  def renew
    @pledge.extend!
    redirect_to goal_path(@goal), notice: t(".success")
  rescue GoalPledge::NotOpenError
    redirect_to goal_path(@goal), alert: t(".not_open")
  end

  def destroy
    @pledge.cancel!
    redirect_to goal_path(@goal), notice: t(".success")
  rescue GoalPledge::NotOpenError
    redirect_to goal_path(@goal), alert: t(".not_open")
  end

  private
    def set_goal
      @goal = Current.family.goals.find(params[:goal_id])
    end

    def set_pledge_accounts
      @pledge_accounts = @goal.linked_accounts_for(Current.user)
    end

    def set_pledge
      @pledge = @goal.goal_pledges.where(account_id: @pledge_accounts.map(&:id)).find(params[:id])
    end

    def pledge_params
      params.require(:goal_pledge).permit(:amount)
    end

    def lookup_account(id)
      return nil if id.blank?
      @pledge_accounts.find { |account| account.id == id }
    end

    def record_not_found
      redirect_to goals_path, alert: t("goals.errors.not_found")
    end
end
