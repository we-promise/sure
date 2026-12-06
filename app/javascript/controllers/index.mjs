// Eagerly register Design System interactive primitives and boot-critical
// controllers whose listeners must be attached before the first user action:
// - confirm-dialog: looked up synchronously by Turbo.config.forms.confirm
// - auto-submit-form: persists immediate toggle/change edits across the app
// - drag-and-drop-import: installs document-level drop prevention before
//   file drop zones are exposed so browsers do not navigate to local CSVs
// - money-field & category-suggestion: formdata normalizers that must run
//   before a user submits a form on a cold or high-latency connection
// - clipboard & clickable-row: invoke user-activation-gated APIs
//   (navigator.clipboard.writeText, window.open) synchronously during clicks
// - select & form-dropdown (DS::Select): Design System primitive with
//   imperative keydown/focus handling and synchronous hidden-input syncing
//   via dropdown:select events
// All other controllers load lazily from the importmap as they enter the DOM.

import { lazyLoadControllersFrom } from "utils/lazy_load_controllers";
import DialogController from "controllers/DS/dialog_controller";
import MenuController from "controllers/DS/menu_controller";
import PopoverController from "controllers/DS/popover_controller";
import TabsController from "controllers/DS/tabs_controller";
import TooltipController from "controllers/DS/tooltip_controller";
import { application } from "controllers/application";
import AutoSubmitFormController from "controllers/auto_submit_form_controller";
import CategorySuggestionController from "controllers/category_suggestion_controller";
import ClickableRowController from "controllers/clickable_row_controller";
import ClipboardController from "controllers/clipboard_controller";
import ConfirmDialogController from "controllers/confirm_dialog_controller";
import DragAndDropImportController from "controllers/drag_and_drop_import_controller";
import FormDropdownController from "controllers/form_dropdown_controller";
import MoneyFieldController from "controllers/money_field_controller";
import SelectController from "controllers/select_controller";

application.register("DS--dialog", DialogController);
application.register("DS--menu", MenuController);
application.register("DS--popover", PopoverController);
application.register("DS--tabs", TabsController);
application.register("DS--tooltip", TooltipController);
application.register("auto-submit-form", AutoSubmitFormController);
application.register("category-suggestion", CategorySuggestionController);
application.register("clickable-row", ClickableRowController);
application.register("clipboard", ClipboardController);
application.register("confirm-dialog", ConfirmDialogController);
application.register("drag-and-drop-import", DragAndDropImportController);
application.register("form-dropdown", FormDropdownController);
application.register("money-field", MoneyFieldController);
application.register("select", SelectController);

lazyLoadControllersFrom("controllers", application);
