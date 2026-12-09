+++
title = "howl.ui.markup.terminal"
+++

# howl.ui.markup.terminal

## Overview

The terminal module parses output geared towards terminals, and returns a
[StyledText] instance containing the result. The primary use of this is to parse
output containing ANSI escape sequences, particularly sequences concerning
colors or text attributes, and get something usable for displaying in an
[ActionBuffer].

--

_See also_:

- [StyledText]
- [ActionBuffer]
- The [spec](@/versions/0.6/doc/spec/ui/markup/terminal_spec.md) for the terminal
module.


## Functions

### (output)

Parses the provided `output`, and returns a [StyledText] instance.

[ActionBuffer]: @/versions/0.6/doc/api/ui/action_buffer.md
[StyledText]: @/versions/0.6/doc/api/ui/styled_text.md
