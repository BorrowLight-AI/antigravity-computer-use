use serde_json::{json, Value};

pub fn all_tools() -> Vec<Value> {
    vec![
        json!({
            "name": "cu_status",
            "description": "Check desktop Accessibility/Screen permissions, display dimensions, frontmost app, and optionally visible windows.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "include_windows": {
                        "type": "boolean",
                        "description": "Include list of visible on-screen windows with window_id, app, title, and logical bounds (default: true)."
                    }
                }
            }
        }),
        json!({
            "name": "cu_ui_tree",
            "description": "Inspect native UI Automation / Accessibility tree for an app/window with smart container pruning. Assigns @e1..@eN handles for ultra-fast, zero-image-traffic UI control.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "app": {
                        "type": "string",
                        "description": "Target app name, executable, or app ID (defaults to frontmost app)."
                    },
                    "window_id": {
                        "type": "integer",
                        "description": "Specific native window ID (HWND on Windows / CGWindowID on macOS)."
                    },
                    "query": {
                        "type": "string",
                        "description": "Optional case-insensitive filter matching title, value, description, or role."
                    },
                    "interactive_only": {
                        "type": "boolean",
                        "description": "Only return interactive controls such as buttons, inputs, tabs, checkboxes (default: true)."
                    },
                    "max_depth": {
                        "type": "integer",
                        "description": "Maximum tree depth to traverse (default: 24)."
                    },
                    "max_elements": {
                        "type": "integer",
                        "description": "Maximum elements to return (default: 80)."
                    },
                    "include_text": {
                        "type": "boolean",
                        "description": "Include static text/headings even when interactive_only is true (default: false)."
                    },
                    "auto_ocr": {
                        "type": "boolean",
                        "description": "Automatically run local OCR in the same call when UI tree returns <5 elements (default: true)."
                    },
                    "ocr_zone": {
                        "type": "string",
                        "enum": ["full", "top", "bottom", "left", "right", "top_half", "bottom_half"],
                        "description": "Optional window subregion for auto_ocr fallback (default: \"full\")."
                    }
                }
            }
        }),
        json!({
            "name": "cu_find_text",
            "description": "Run local OS OCR on a window or screen to locate text and assign @t1..@tN handles with exact coordinates (0 bytes image traffic).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {
                        "type": "string",
                        "description": "Text to search for (optional; if omitted returns all recognized text blocks)."
                    },
                    "app": {
                        "type": "string",
                        "description": "Target app name, executable, or app ID (defaults to frontmost window)."
                    },
                    "exact": {
                        "type": "boolean",
                        "description": "Require exact match instead of substring match (default: false)."
                    },
                    "languages": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "OCR recognition languages, e.g. [\"zh-Hans\", \"en-US\"]."
                    },
                    "zone": {
                        "type": "string",
                        "enum": ["full", "top", "bottom", "left", "right", "top_half", "bottom_half"],
                        "description": "Subregion of the window to OCR for 3-5x faster speed and fewer tokens (default: \"full\")."
                    },
                    "fast": {
                        "type": "boolean",
                        "description": "Use fast OCR recognition level for sub-100ms scans (default: false)."
                    }
                }
            }
        }),
        json!({
            "name": "cu_screenshot",
            "description": "Capture a compressed JPEG screenshot (window-first by default) with automatic scaling, optional @eN Set-of-Mark annotations, 100px coordinate grid ruler (`grid`), and hash deduplication.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "target": {
                        "type": "string",
                        "enum": ["window", "screen", "region"],
                        "description": "Capture target scope (default: \"window\")."
                    },
                    "app": {
                        "type": "string",
                        "description": "Target app name, executable, or app ID for window capture."
                    },
                    "window_id": {
                        "type": "integer",
                        "description": "Specific native window ID to capture."
                    },
                    "region": {
                        "type": "object",
                        "properties": {
                            "x": {"type": "number"},
                            "y": {"type": "number"},
                            "width": {"type": "number"},
                            "height": {"type": "number"}
                        },
                        "required": ["x", "y", "width", "height"],
                        "description": "Screen region to capture when target=\"region\"."
                    },
                    "max_dim": {
                        "type": "integer",
                        "description": "Maximum pixel dimension of longest edge (default: 1280)."
                    },
                    "quality": {
                        "type": "number",
                        "description": "JPEG compression quality 0.1-1.0 (default: 0.72)."
                    },
                    "annotate": {
                        "type": "boolean",
                        "description": "Overlay @eN bounding boxes from last cu_ui_tree (default: false)."
                    },
                    "grid": {
                        "type": "boolean",
                        "description": "Overlay a 100px image_x/image_y coordinate grid and edge ruler for reading custom-drawn icon positions directly (default: false; auto-enabled when annotate=true and UI tree is empty)."
                    },
                    "skip_if_unchanged": {
                        "type": "boolean",
                        "description": "Skip returning image bytes if SHA256 matches previous capture (default: false)."
                    }
                }
            }
        }),
        json!({
            "name": "cu_act",
            "description": "Run up to 20 ordered steps. Default `auto` mode tries silent background UIA/AX actions first and falls back to micro-switch + instant cursor/focus restore only for custom-drawn UIs or pointer gestures. Strict `AG_CU_INPUT_MODE=background` allows accessible background controls only.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "type": {
                        "type": "string",
                        "enum": ["click", "double_click", "right_click", "move", "type", "key", "scroll", "drag", "wait", "focus_app", "launch_app"],
                        "description": "Action type for single-action invocation."
                    },
                    "ref": {"type": "string", "description": "Target handle like @e1 or @t2."},
                    "x": {"type": "number", "description": "Global screen X coordinate."},
                    "y": {"type": "number", "description": "Global screen Y coordinate."},
                    "image_x": {"type": "number", "description": "X pixel coordinate on the last cu_screenshot image."},
                    "image_y": {"type": "number", "description": "Y pixel coordinate on the last cu_screenshot image."},
                    "to_ref": {"type": "string", "description": "Drag destination @ref."},
                    "to_x": {"type": "number", "description": "Drag destination X."},
                    "to_y": {"type": "number", "description": "Drag destination Y."},
                    "to_image_x": {"type": "number", "description": "Drag destination image X."},
                    "to_image_y": {"type": "number", "description": "Drag destination image Y."},
                    "text": {"type": "string", "description": "Text to type."},
                    "key": {"type": "string", "description": "Key or hotkey like \"return\", \"ctrl+c\", \"ctrl+shift+p\"."},
                    "dx": {"type": "number", "description": "Horizontal scroll delta in pixels."},
                    "dy": {"type": "number", "description": "Vertical scroll delta in pixels (negative scrolls down)."},
                    "ms": {"type": "integer", "description": "Wait duration in milliseconds (max 5000)."},
                    "app": {"type": "string", "description": "App name/executable/ID for launch_app/focus_app or target app context."},
                    "background": {"type": "boolean", "description": "For launch_app: open/reopen without stealing active focus (default: true). Ignored as a launch blocker unless AG_CU_INPUT_MODE=background."},
                    "clear": {"type": "boolean", "description": "Select-all and delete before typing."},
                    "submit": {"type": "boolean", "description": "Press Return/Enter after typing."},
                    "method": {"type": "string", "enum": ["auto", "ax", "unicode", "paste"], "description": "Background auto inserts or sets value. clear or ax replaces the value. paste requires foreground mode."},
                    "prefer_ax": {"type": "boolean", "description": "Prefer background UIA/AX pattern action over physical click for @eN refs (default: true)."},
                    "restore_focus": {"type": "boolean", "description": "Foreground mode only: restore previous app focus (default true)."},
                    "restore_cursor": {"type": "boolean", "description": "Foreground mode only: restore cursor (default true)."},
                    "actions": {
                        "type": "array",
                        "description": "Batch sequence of up to 20 action objects using the same fields above.",
                        "items": {"type": "object"}
                    },
                    "confirmed": {
                        "type": "boolean",
                        "description": "Explicit user confirmation to override safety guard on sensitive apps/password fields/hotkeys."
                    },
                    "observe_after": {
                        "type": "object",
                        "description": "Optional background observation to run immediately after actions complete and focus/cursor are restored, eliminating an extra round-trip.",
                        "properties": {
                            "mode": {
                                "type": "string",
                                "enum": ["ocr", "ui_tree", "screenshot"],
                                "description": "Observation method."
                            },
                            "zone": {
                                "type": "string",
                                "enum": ["full", "top", "bottom", "left", "right", "top_half", "bottom_half"],
                                "description": "Region for ocr or ui_tree auto_ocr fallback (default: \"full\")."
                            },
                            "app": {"type": "string", "description": "Target app override for observation."},
                            "query": {"type": "string", "description": "Optional filter query for ocr or ui_tree."},
                            "fast": {"type": "boolean", "description": "Fast OCR mode (Latin only; CJK auto-uses accurate)."},
                            "annotate": {"type": "boolean", "description": "Overlay @eN boxes when mode=\"screenshot\"."},
                            "grid": {"type": "boolean", "description": "Overlay a 100px image_x/image_y coordinate grid when mode=\"screenshot\"."}
                        },
                        "required": ["mode"]
                    }
                }
            }
        }),
        json!({
            "name": "cu_read_element",
            "description": "Read full value, role, attributes, and actions of an @eN element or the currently focused UI element.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "ref": {"type": "string", "description": "Element ref like @e1. If omitted, reads currently focused element."},
                    "app": {"type": "string", "description": "Optional app name/ID when reading focused element."},
                    "max_chars": {"type": "integer", "description": "Maximum characters to return for value text (default: 4000)."}
                }
            }
        }),
        json!({
            "name": "cu_clipboard",
            "description": "Read or write the system clipboard text directly without GUI steps.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "enum": ["read", "write"],
                        "description": "Whether to read or write clipboard."
                    },
                    "text": {"type": "string", "description": "Text to write when action=\"write\"."},
                    "max_chars": {"type": "integer", "description": "Max characters to read (default: 8000)."}
                },
                "required": ["action"]
            }
        }),
        json!({
            "name": "cu_window",
            "description": "Manage an explicitly identified window (`focus`, `move_resize`, `minimize`, `close`). Strict `AG_CU_INPUT_MODE=background` protects the active app and disables focus.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "enum": ["focus", "move_resize", "minimize", "close"],
                        "description": "Window management action."
                    },
                    "app": {"type": "string", "description": "Target app name, executable, or app ID."},
                    "window_id": {"type": "integer", "description": "Target native window ID."},
                    "x": {"type": "number", "description": "Target X for move_resize."},
                    "y": {"type": "number", "description": "Target Y for move_resize."},
                    "width": {"type": "number", "description": "Target width for move_resize."},
                    "height": {"type": "number", "description": "Target height for move_resize."},
                    "confirmed": {"type": "boolean", "description": "Required when closing a sensitive app window."}
                },
                "required": ["action"]
            }
        }),
    ]
}
