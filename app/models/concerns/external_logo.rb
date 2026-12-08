module ExternalLogo
  def logo_url
    url = super
    # Older databases and Sure exports can contain generated Brandfetch URLs.
    return if url&.match?(%r{\A(?:https?:)?//(?:[a-z0-9-]+\.)*brandfetch\.io\.?(?=[:/?#]|\z)}i)

    url
  end
end
