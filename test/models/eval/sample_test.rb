require "test_helper"

class Eval::SampleTest < ActiveSupport::TestCase
  test "normalizes a website to its bare domain, keeping subdomains other than www" do
    {
      "netflix.com" => "netflix.com",
      "https://www.Netflix.com/" => "netflix.com",
      "http://netflix.com:443/browse?x=1" => "netflix.com",
      "help.netflix.com" => "help.netflix.com",
      "bmf.gv.at." => "bmf.gv.at",
      " null " => nil,
      "" => nil,
      nil => nil
    }.each do |input, domain|
      domain.nil? ? assert_nil(Eval::Sample.normalize_domain(input), input.inspect) : assert_equal(domain, Eval::Sample.normalize_domain(input), input.inspect)
    end
  end
end
