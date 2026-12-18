class ChatReservationsController < ApplicationController
  include AiFeatureGuard

  requires_ai :chat

  def create
    reservation = ChatReservation.for(Current.user)
    bubble = reservation.bubble(reservation.hold!)
    render turbo_stream: turbo_stream.update_all(ChatReservation::TARGETS, partial: "chats/reservation", locals: { bubble: bubble })
  end
end
