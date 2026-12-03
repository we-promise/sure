# Ai::PdfReading#answer as one step of Ai::GenerationJob, so a feature that reads an upload keeps
# the job's outbox, delivery, sweep and `ai_failed`. A requester's `ai_generation` returns one
# (Ai::PdfReading#as_generation). Its `call` reads the whole file in that one step (a receipt is a
# few pages), so nothing is left for a later job; `outcome` says which way and model answered,
# for the requester to remember (Ai::PdfReading::Remembered). It has no shadow.
class Ai::PdfReading::Generation
  attr_reader :outcome

  def initialize(reading, generation_class, start:, accept:, args:)
    @reading, @generation_class, @start, @accept, @args = reading, generation_class, start, accept, args
  end

  def feature_key = @reading.feature
  def family = @reading.family
  def items = nil
  def shadow_compare = nil
  # The model Auto started from, which Remembered keys the way by.
  def tuned_model = @reading.model&.name

  def call(cancelled: nil, **)
    @outcome = @reading.answer(@generation_class, start: @start, cancelled:, accept: @accept, **@args)
    Ai::Result.new(value: outcome.value, route: @reading.plan.routes.find { _1.model.name == outcome.model })
  rescue Ai::Error::Base => error
    Ai::Result.failure(error)
  end
end
