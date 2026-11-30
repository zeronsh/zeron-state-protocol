--!strict
-- The Zeron State Protocol, for Luau.

local ask = require("@self/ask")
local client = require("@self/client")
local mirror = require("@self/mirror")
local text = require("@self/text")

export type Client = client.Client
export type Device = client.Device
export type Call = client.Call
export type Call_Options = client.Call_Options

return table.freeze({
	connect = client.connect,
	string = client.columns.string,
	number = client.columns.number,
	boolean = client.columns.boolean,
	row = client.columns.row,
	custom = client.columns.custom,
	where = ask.where,
	text = client.columns.text,
	author = client.columns.author,
	authors = client.columns.authors,
	Text = text,
	mirror = mirror,
	-- Whether what flushed() or an editor says of what was written is that it may or may not be durable: said to a node
	-- that may have taken it, and never acknowledged. Look before writing it again. Otherwise, it never was.
	uncertain = client.uncertain,
})
