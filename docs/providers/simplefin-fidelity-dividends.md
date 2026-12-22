# SimpleFIN dividend metadata

SimpleFIN amounts use the banking sign convention. Sure negates them: a positive raw dividend is an inflow, and a negative raw cancellation is an outflow. No institution-specific absolute-value conversion is applied.

For investment accounts, an anchored `DIVIDEND RECEIVED` provider description selects the `Dividend` activity label, even when the displayed name starts with a payee. Signed reversals reduce dividend totals. Existing labels and protected entries keep the shared import adapter's existing protection semantics.

SimpleFIN replaces its owned transaction metadata namespace on ordinary imports, removing optional fields the provider no longer sends. Unrelated namespaces and top-level exchange rates are preserved. User-modified and name-locked entries retain the description, payee and memo that produced their retained name, including the absence of individual source fields. Excluded and import-locked entries retain the existing skip behavior.
