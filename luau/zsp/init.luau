--!strict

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
	uncertain = client.uncertain,
	undelivered = client.undelivered,
})
