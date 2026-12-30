# .env.example ships these blank, and a blank value means unset.
Rails.application.configure do
  config.x.product_name = ENV["PRODUCT_NAME"].presence || "Sure"
  config.x.brand_name = ENV["BRAND_NAME"].presence || "FOSS"
end
