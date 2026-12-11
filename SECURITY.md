# Security

## Report a problem

Please report security problems privately, never in a public issue. Email shengtselin@gmail.com with "jupynvim security" in the subject. Only the maintainer reads these reports.

Say what you did, what happened and what you expected. Include the output of `:checkhealth jupynvim`, your operating system and your terminal. Leave out passwords, keys and private notebooks, since a report never needs them.

You'll get a reply within a week. When the fix is released, its notes thank you by name, unless you'd rather not be named.

## What counts

Anything in jupynvim itself, the programs it downloads, or its releases. For example:

- opening a notebook runs code before you ask it to;
- text, an image or HTML in a notebook reaches your files, your terminal or the network in a way it shouldn't;
- a downloaded file is used although its check failed, or someone else could swap it;
- another user of the same computer can reach your kernels or read your files through jupynvim;
- a notebook on a remote computer can run something on yours.

## What belongs elsewhere

- Problems in Neovim, Jupyter, a kernel, your terminal or a browser go to the people who make them.
- Code in a notebook can do whatever you can do, once you run it. That is how notebooks work everywhere, so only run the ones you trust.

## Versions that get fixes

Security fixes go into the newest release.

## How downloads are checked

jupynvim checks every program it downloads before it runs it. [What jupynvim downloads](docs/downloads.md) explains how, and how to check a file yourself.
