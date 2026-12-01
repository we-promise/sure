# Repairs a database the first MoneyMoney import left with duplicate accounts
# and duplicate bookings. Dry run by default:
#
#   bin/rails moneymoney:merge_duplicates
#   bin/rails moneymoney:merge_duplicates[apply]
#   bin/rails moneymoney:merge_duplicates[apply,destroy]
#
# Run it only after the bunq pagination fix is deployed and the accounts have
# re-synced (see the runbook in .tmp/moneymoney-import-repair-runbook.md):
# otherwise the bank keeps refilling its side while the merge runs.
namespace :moneymoney do
  desc "Merge the duplicate accounts a MoneyMoney import created (dry run unless apply is given)"
  task :merge_duplicates, [ :mode, :destroy ] => :environment do |_task, args|
    apply = args[:mode].to_s == "apply"
    destroy = args[:destroy].to_s == "destroy"

    if destroy && !apply
      abort "Refusing to destroy anything in a dry run. Use moneymoney:merge_duplicates[apply,destroy]."
    end

    repair = MoneyMoneyImport::DuplicateRepair.new(apply: apply, destroy: destroy)
    result = repair.call

    puts MoneyMoneyImport::DuplicateRepair.report(result, applied: apply)
    puts
    puts apply ? "Done. Re-run without arguments to confirm everything is clean." :
                 "This was a dry run. Re-run with moneymoney:merge_duplicates[apply] to write."
  end
end
