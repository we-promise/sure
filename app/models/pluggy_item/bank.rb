# frozen_string_literal: true

# The bank behind a Meu Pluggy connection. Pluggy's API names Meu Pluggy as
# such a connection's institution, but its bank accounts carry the bank's
# COMPE code, from the Banco Central's list of payment system participants,
# at the start of bankData.transferNumber ("341/0001/12345-6"). Credit cards
# and investments carry no code, so a connection without a bank account, or
# with a code not listed here, names no bank.
#
# Each bank is [name, domain, Pluggy connector id]. The id is the bank's Open
# Finance connector in Pluggy's coverage docs, and names its icon on Pluggy's
# CDN, which is also what Meu Pluggy shows; nil where Pluggy has no icon.
class PluggyItem::Bank
  ICON_URL = "https://cdn.pluggy.ai/assets/connector-icons/%<id>s.svg"

  BANKS = {
    "001" => [ "Banco do Brasil", "bb.com.br", 611 ],
    "033" => [ "Santander", "santander.com.br", 608 ],
    "041" => [ "Banrisul", "banrisul.com.br", 659 ],
    "070" => [ "BRB", "brb.com.br", nil ],
    "077" => [ "Inter", "inter.co", nil ],
    "102" => [ "XP", "xpi.com.br", 602 ],
    "104" => [ "Caixa", "caixa.gov.br", 619 ],
    "121" => [ "Agibank", "agibank.com.br", nil ],
    "197" => [ "Stone", "stone.com.br", 787 ],
    "208" => [ "BTG Pactual", "btgpactual.com", nil ],
    "212" => [ "Banco Original", "original.com.br", nil ],
    "237" => [ "Bradesco", "bradesco.com.br", 603 ],
    "260" => [ "Nubank", "nubank.com.br", 612 ],
    "290" => [ "PagBank", "pagbank.com.br", 692 ],
    "323" => [ "Mercado Pago", "mercadopago.com.br", 606 ],
    "336" => [ "C6 Bank", "c6bank.com.br", 626 ],
    "341" => [ "Itaú", "itau.com.br", 601 ],
    "380" => [ "PicPay", "picpay.com", 651 ],
    "403" => [ "Cora", "cora.com.br", nil ],
    "422" => [ "Safra", "safra.com.br", 629 ],
    "536" => [ "Neon", "neon.com.br", 689 ],
    "623" => [ "Banco Pan", "bancopan.com.br", 657 ],
    "748" => [ "Sicredi", "sicredi.com.br", 661 ],
    "756" => [ "Sicoob", "sicoob.com.br", nil ]
  }.freeze

  TRANSFER_NUMBER_CODE = %r{\A\s*(\d{1,3})\s*/}

  # Institution attributes for the first listed bank among the accounts'
  # transfer numbers, or nil.
  def self.institution_attributes_for(accounts_data)
    name, domain, = Array(accounts_data).lazy.filter_map { |account| BANKS[code_for(account)] }.first
    return unless name

    { institution_name: name, institution_url: "https://#{domain}", institution_domain: domain, institution_color: nil }
  end

  # The icon of the listed bank with this domain, or nil.
  def self.icon_url_for(domain)
    return if domain.blank?

    _name, _domain, connector_id = BANKS.values.find { |_, bank_domain| bank_domain == domain }
    format(ICON_URL, id: connector_id) if connector_id
  end

  def self.code_for(account)
    transfer_number = account.is_a?(Hash) ? account.dig("bankData", "transferNumber") : nil
    match = TRANSFER_NUMBER_CODE.match(transfer_number.to_s)
    match && match[1].rjust(3, "0")
  end
end
