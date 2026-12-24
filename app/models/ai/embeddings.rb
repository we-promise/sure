# Embeddings for the vector store: `index` for a document's chunks (`embed`) and
# `query` for a search (`search_documents`, recorded under its own feature). Both run the first
# embedding model on the `embed` route, with no failover: a vector from another model doesn't
# compare with the stored ones. An `embed` route on an OpenAI vector store has no
# embedding model here; the store embeds for itself.
module Ai::Embeddings
  BATCH_SIZE = 50   # texts per embedding request
  DIGEST_SIZE = 12

  module_function

  def index(texts, family:, user: nil)
    model = model_for(:embed, family:, user:)
    Array(texts).each_slice(BATCH_SIZE).flat_map do |slice|
      embed(model, :embed, family, slice)
    end
  end

  def query(text, family:, user: nil)
    embed(model_for(:search_documents, family:, user:), :search_documents, family, [ text ]).first
  end

  # The embedding model the route sends to, or Ai::Error::Unavailable with the router's reason.
  def model_for(feature, family:, user: nil)
    plan = Ai::Router.new(family:, user:).resolve(feature)
    raise Ai::Error::Unavailable, plan.reason unless plan.is_a?(Ai::Plan)

    route = plan.routes.find { _1.model.capable?(:embedding) && !_1.endpoint.vector_store? }
    raise Ai::Error::Unavailable, :capability_missing unless route

    route.model
  end

  # What a family's search copies are made with: the store, the `embed` route's endpoint and model,
  # and, on a vector store endpoint, a digest of its address and the family's own key: that store
  # lives on one server, in the key's account, so a new address or key is a new store. An embedding
  # model's vectors compare whatever server or key made them, so there neither is part of it. nil
  # without a route. Copies made with another identity aren't searched (Family#older_documents).
  def identity(family)
    route = family.ai_routes_for(:embed).first
    return unless route

    if route.endpoint.vector_store?
      place = [ Ai::Transport::Http.openai_base(route.endpoint), (route.endpoint.api_key if family_key?(family, route)) ]
      digest = "+#{Digest::SHA256.hexdigest(place.compact.join("\n")).first(DIGEST_SIZE)}"
    end
    "#{Ai::Config.current.vector_store_backend}:#{route.endpoint.name}/#{route.model.name}#{digest}"
  end

  # The endpoint and model an identity names.
  def named_in(identity) = identity.split(":", 2).last.sub(/\+\h{#{DIGEST_SIZE}}\z/, "").split("/", 2)

  # Whether the family's own key runs its `embed` route.
  def family_key?(family, route = family.ai_routes_for(:embed).first)
    route.present? && Ai::Config.current.family_key?(route.endpoint)
  end

  def embed(model, feature, family, texts)
    request = Ai::Transport::Base::EmbedRequest.new(feature:, family:, model:, texts:)
    Ai::Transport.for(model.endpoint).embed(request).vectors
  end
end
