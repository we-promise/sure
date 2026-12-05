// Eagerly register Design System interactive primitives so menus, popovers,
// dialogs, tabs, and tooltips respond immediately on first interaction.
// All other controllers load lazily from the importmap as they enter the DOM.

import { lazyLoadControllersFrom } from "@hotwired/stimulus-loading";
import DialogController from "controllers/DS/dialog_controller";
import MenuController from "controllers/DS/menu_controller";
import PopoverController from "controllers/DS/popover_controller";
import TabsController from "controllers/DS/tabs_controller";
import TooltipController from "controllers/DS/tooltip_controller";
import { application } from "controllers/application";

application.register("DS--dialog", DialogController);
application.register("DS--menu", MenuController);
application.register("DS--popover", PopoverController);
application.register("DS--tabs", TabsController);
application.register("DS--tooltip", TooltipController);

lazyLoadControllersFrom("controllers", application);
