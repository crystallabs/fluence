class HomeController < ApplicationController
  # get /
  def index
    acl_permit! :read, Fluence::OPTIONS.homepage
    redirect_to Fluence::OPTIONS.homepage
  end
end
