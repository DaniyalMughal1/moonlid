import Foundation

/// `freefall serve` with Moonlid's planner adjustments. Freefall itself stays
/// the pinned, reviewed commit, unchanged on disk: this small script wraps two
/// of its functions inside the service process before the service starts. It
/// is written next to the control socket at launch, like `FreefallBridgeShim`.
///
/// `scripts/bench-freefall-model.py` reads `source` from this file and runs
/// the same `apply`, so the benchmark measures what the app runs.
public enum FreefallPlannerShim {
    public static let fileName = "skydive_freefall_serve.py"
    /// Set to "local" for a model on this Mac: the planner's prompt gets `LOCAL_NOTES`.
    public static let notesVariable = "SKYDIVE_PLANNER_NOTES"

    public static let source = #"""
    """Moonlid: `freefall serve` with Moonlid's planner adjustments.

    Freefall is the pinned, reviewed commit, unchanged. This wraps it in the
    service process only, before the service starts:
    - Freefall's line parser reads `click X Y [left]` as `click X Y left`.
      Freefall's prompt writes optional arguments in brackets
      (`click X Y [left|right|middle] [xN]`) and small models copy the
      brackets. Only one known option inside brackets is read; anything else
      is refused exactly as before.
    - With SKYDIVE_PLANNER_NOTES=local (Moonlid sets it for a model on this
      Mac), the planner's prompt ends with LOCAL_NOTES. Guide mode's prompt is
      left as it is.
    scripts/bench-freefall-model.py runs this same `apply`.
    """
    import os
    import re
    import sys

    import freefall.brain.loop as loop
    import freefall.commands as commands

    LOCAL_NOTES = """
    Typing into a field:
    - type only reaches the field that has keyboard focus. Unless the screenshot shows the text cursor already in that field, click the field first, then type. For "search for cats" with the search field at 300 210, write:
    click 300 210
    type "cats"
    """

    # The same leading decoration Freefall's parser strips (bullets, numbering, backticks).
    _CLICK = re.compile(r"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?(?:click|rightclick|right_click)\b", re.I)
    _BRACKETED = re.compile(r"\[\s*(left|right|middle|x[1-3])\s*\]", re.I)


    def unbracket(line):
        """`click 10 20 [left]` -> `click 10 20 left`; every other line unchanged."""
        if "[" not in line or not _CLICK.match(line):
            return line
        return _BRACKETED.sub(r"\1", line)


    def apply(env):
        """Install the adjustments in this process, once."""
        if getattr(commands, "_moonlid_applied", False):
            return
        parse_line = commands.parse_line

        def moonlid_parse_line(line, **kwargs):
            return parse_line(unbracket(line), **kwargs)

        commands.parse_line = moonlid_parse_line
        if env.get("SKYDIVE_PLANNER_NOTES") == "local":
            system_prompt = loop.system_prompt

            def moonlid_system_prompt(space="pixels", **kwargs):
                prompt = system_prompt(space, **kwargs)
                return prompt if kwargs.get("guide") else prompt + LOCAL_NOTES

            loop.system_prompt = moonlid_system_prompt
        commands._moonlid_applied = True


    if __name__ == "__main__":
        apply(os.environ)
        from freefall.cli import main

        sys.exit(main(sys.argv[1:]))
    """#
}
