// Eagerly register Design System interactive primitives, the global confirm
// dialog (looked up synchronously by Turbo.config.forms.confirm), and
// money-field (installs a formdata normalizer so comma decimals never submit
// raw before a lazy import resolves). All other controllers load lazily from
// the importmap as they enter the DOM.

import { lazyLoadControllersFrom } from "@hotwired/stimulus-loading";
import DialogController from "controllers/DS/dialog_controller";
import MenuController from "controllers/DS/menu_controller";
import PopoverController from "controllers/DS/popover_controller";
import TabsController from "controllers/DS/tabs_controller";
import TooltipController from "controllers/DS/tooltip_controller";
import { application } from "controllers/application";
import ConfirmDialogController from "controllers/confirm_dialog_controller";
import MoneyFieldController from "controllers/money_field_controller";

application.register("DS--dialog", DialogController);
application.register("DS--menu", MenuController);
application.register("DS--popover", PopoverController);
application.register("DS--tabs", TabsController);
application.register("DS--tooltip", TooltipController);
application.register("confirm-dialog", ConfirmDialogController);
application.register("money-field", MoneyFieldController);

lazyLoadControllersFrom("controllers", application);
